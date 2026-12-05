#include "ModelDescriptor.hpp"
#include "GgufImage.hpp"
#include "GgufTarget.hpp"
#include "SafetensorsImage.hpp"
#include "WeightStore.hpp"
#include "metal/abi/DraftAttention.h"
#include "metal/abi/ExecutionGeometry.h"
#include "metal/abi/PagedAttention.h"
#include "ops/MoE.hpp"

#import <Foundation/Foundation.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <fnmatch.h>
#include <initializer_list>
#include <iterator>
#include <numeric>
#include <optional>
#include <regex>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <unordered_set>
#include <utility>

namespace splash::model {
namespace {

// A model's records and configurations are kilobytes of JSON: a file past
// this is not one and is not read.
constexpr uint64_t kMaximumJsonBytes = 1 << 20;

// The JSON object of the file at path; with sha256, the SHA-256 of its bytes
// too.
NSDictionary *readObject(const std::filesystem::path &path,
                         std::string_view label, std::string *sha256 = nullptr) {
  std::error_code sizeError;
  const uintmax_t bytes = std::filesystem::file_size(path, sizeError);
  if (!sizeError && bytes > kMaximumJsonBytes)
    throw std::invalid_argument(std::string(label) + " exceeds " +
                                std::to_string(kMaximumJsonBytes) + " bytes");
  NSString *nativePath = [NSString stringWithUTF8String:path.c_str()];
  if (!nativePath)
    throw std::invalid_argument(std::string(label) +
                                " path is not representable");
  NSError *readError = nil;
  NSData *data = [NSData dataWithContentsOfFile:nativePath
                                        options:0
                                          error:&readError];
  if (!data) {
    const char *description = readError.localizedDescription.UTF8String;
    throw std::invalid_argument("could not read " + std::string(label) +
                                ": " +
                                (description ? description
                                             : "unknown read error"));
  }
  if (sha256)
    *sha256 = weightDigest(std::span<const uint8_t>(static_cast<const uint8_t *>(data.bytes), data.length));
  NSError *parseError = nil;
  id value = [NSJSONSerialization JSONObjectWithData:data
                                             options:0
                                               error:&parseError];
  if (![value isKindOfClass:[NSDictionary class]]) {
    const char *description = parseError.localizedDescription.UTF8String;
    throw std::invalid_argument("could not parse " + std::string(label) +
                                ": " +
                                (description ? description
                                             : "expected a JSON object"));
  }
  return static_cast<NSDictionary *>(value);
}

NSDictionary *requireObject(NSDictionary *object, NSString *key,
                            std::string_view label) {
  id value = object[key];
  if (![value isKindOfClass:[NSDictionary class]])
    throw std::invalid_argument(std::string(label) + " must be an object");
  return static_cast<NSDictionary *>(value);
}

NSArray *requireArray(NSDictionary *object, NSString *key,
                      std::string_view label) {
  id value = object[key];
  if (![value isKindOfClass:[NSArray class]])
    throw std::invalid_argument(std::string(label) + " must be an array");
  return static_cast<NSArray *>(value);
}

std::string requireString(NSDictionary *object, NSString *key,
                          std::string_view label) {
  id value = object[key];
  if (![value isKindOfClass:[NSString class]])
    throw std::invalid_argument(std::string(label) + " must be a string");
  const char *text = static_cast<NSString *>(value).UTF8String;
  if (!text || !*text)
    throw std::invalid_argument(std::string(label) + " must not be empty");
  return text;
}

// The text of a JSON string, which a lone surrogate escape leaves without one.
std::string requireText(id value, std::string_view label) {
  const char *text = [value isKindOfClass:[NSString class]] ? static_cast<NSString *>(value).UTF8String : nullptr;
  if (!text) throw std::invalid_argument(std::string(label) + " must be a string");
  return text;
}

// A value that is not the runtime's is refused naming its source, what the
// model was installed from or the assembly's own record, beside the runtime:
// "mismatch: safetensors 47, runtime 48".
void requireEqual(std::string_view actual, std::string_view expected,
                  std::string_view source, std::string_view label) {
  if (actual != expected) {
    throw std::invalid_argument(std::string(label) + " mismatch: " + std::string(source) +
                                " " + std::string(actual) + ", runtime " +
                                std::string(expected));
  }
}

// The one rule every number of a record or configuration is read by: a JSON
// number, never a boolean.
NSNumber *requireNumber(id value, std::string_view label) {
  if (![value isKindOfClass:[NSNumber class]] ||
      CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID())
    throw std::invalid_argument(std::string(label) + " must be a number");
  return value;
}

// A number equal to the value expected. A config saved from Python may write
// a whole number as a float, rope_theta=1e7 as 10000000.0, which equals that
// integer; every value expected is exact as a double.
void requireNumber(id value, double expected, std::string_view source,
                   std::string_view label) {
  NSNumber *number = requireNumber(value, label);
  if (number.doubleValue != expected)
    throw std::invalid_argument(std::string(label) + " mismatch: " + std::string(source) +
                                " " + number.description.UTF8String + ", runtime " +
                                @(expected).description.UTF8String);
}

// A whole number from 0 to 2^32 - 1, which may be written as a float.
uint32_t requireWhole(id value, std::string_view label) {
  const double number = requireNumber(value, label).doubleValue;
  if (!(number >= 0 && number <= UINT32_MAX) || number != std::floor(number))
    throw std::invalid_argument(std::string(label) + " must be a whole number");
  return static_cast<uint32_t>(number);
}

// A key and the number it must hold.
struct ExpectedNumber final {
  template <class Number>
  ExpectedNumber(const char *key, Number value)
      : key(key), value(static_cast<double>(value)) {}
  const char *key;
  double value;
};

// The numbers object holds at the keys, which errors name after `where`.
void requireNumbers(NSDictionary *object, std::string_view source, std::string_view where,
                    std::initializer_list<ExpectedNumber> fields) {
  for (const ExpectedNumber &field : fields)
    requireNumber(object[@(field.key)], field.value, source,
                  std::string(where) + " " + field.key);
}

// The JSON booleans, never numbers, object holds at the keys.
void requireBooleans(NSDictionary *object, std::string_view where,
                     std::initializer_list<std::pair<const char *, bool>> fields) {
  for (const auto &[key, expected] : fields) {
    id value = object[@(key)];
    if (![value isKindOfClass:[NSNumber class]] ||
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() ||
        [value boolValue] != expected)
      throw std::invalid_argument(std::string(where) + " " + key + " must be " +
                                  (expected ? "true" : "false"));
  }
}

// The value at key, or nil where the object leaves it out or states null,
// as a config saved from Python states an option left unset (RadixArk's
// DFlash2 config: num_target_layers, final_logit_softcapping, ... null):
// an optional key reads either as absent.
id stated(NSDictionary *object, NSString *key) {
  id value = object[key];
  return [value isKindOfClass:[NSNull class]] ? nil : value;
}

// A JSON boolean, never a number.
bool requireBoolean(NSDictionary *object, NSString *key, std::string_view label) {
  id value = object[key];
  if (![value isKindOfClass:[NSNumber class]] || CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID())
    throw std::invalid_argument(std::string(label) + " must be true or false");
  return [value boolValue];
}

// The booleans object states at keys, where it states them (stated): each
// the one expected.
void requireStatedBooleans(NSDictionary *object, std::string_view where,
                           std::initializer_list<std::pair<const char *, bool>> fields) {
  for (const auto &[key, expected] : fields)
    if (stated(object, @(key)))
      requireBooleans(object, where, {{key, expected}});
}

// Each of `layers` layers' type in a layer_types array, the one
// `expected(layer)` names, asked in layer order.
template <class Expected>
void requireLayerTypes(NSArray *types, uint32_t layers, Expected expected, std::string_view source,
                       std::string_view label) {
  if (types.count != layers)
    throw std::invalid_argument(std::string(label) + " count mismatch: " + std::string(source) + " " +
                                std::to_string(types.count) + ", runtime " + std::to_string(layers));
  for (uint32_t layer = 0; layer < layers; ++layer) {
    NSString *type = expected(layer);
    if (![types[layer] isEqual:type])
      throw std::invalid_argument(std::string(label) + " " + std::to_string(layer) + " must be " + type.UTF8String);
  }
}

// A target's: linear_attention for a GDN layer; for an attention layer,
// sliding_attention where a window bounds it (kv::Layout::windowed), else
// full_attention.
void requireLayerTypes(NSArray *types, const QwenHybridLayout &target,
                       std::string_view source, std::string_view label) {
  if (types.count != target.layers)
    throw std::invalid_argument(std::string(label) + " count mismatch: " + std::string(source) +
                                " " + std::to_string(types.count) + ", runtime " +
                                std::to_string(target.layers));
  for (uint32_t layer = 0, attention = 0; layer < target.layers; ++layer) {
    NSString *expected = !target.isFullAttentionLayer(layer)       ? @"linear_attention"
                         : target.kvLayout().windowed(attention++) ? @"sliding_attention"
                                                                   : @"full_attention";
    if (![types[layer] isEqual:expected])
      throw std::invalid_argument(std::string(label) + " " +
                                  std::to_string(layer) + " must be " +
                                  expected.UTF8String);
  }
}

// Each family's native window, which its config's max_position_embeddings
// states, and the window YaRN stretches it to fit the runtime's KV ceiling.
template <class Layout> constexpr bool fitsKvCeiling(const Layout &layout) {
  return layout.nativeContextTokens <= kv::kMaximumLogicalTokens &&
         layout.yarnContextTokens <= kv::kMaximumLogicalTokens;
}
static_assert([] {
  bool fits = true;
  forEachFamily([&](const auto &layout) { fits = fits && fitsKvCeiling(layout); });
  return fits;
}(), "a family's window exceeds the runtime's KV ceiling");

// The name errors give an upstream target's source: its format, safetensors
// for MLX, Model Optimizer and compressed-tensors checkpoints alike.
std::string_view sourceName(TargetSource source) {
  return source == TargetSource::Safetensors ? "safetensors" : "GGUF";
}

// The model README.md's Models table lists for a family whose name is not
// the family's, its fine-tune of the family's architecture.
constexpr std::pair<std::string_view, std::string_view> kListedModels[]{
    {"Qwen3.5-122B-A10B", "Ornith-1.5-122B"},
};

// Whether a text config of model type `type` is of `layout`'s architecture:
// its modelType or another its checkpoints name (otherModelTypes).
template <class Layout> bool readsModelType(const Layout &layout, std::string_view type) {
  return layout.modelType == type || std::ranges::find(Layout::otherModelTypes, type) != Layout::otherModelTypes.end();
}
// The refusal of a model of none of the families Splash serves: what tells it
// from the family its config's model type names, or that it names none. Each
// family is named, and after it the model the README lists for it where that
// is another name, so a user finds the model they read of.
std::invalid_argument unsupportedModel(const std::string &difference) {
  std::string supported;
  forEachFamily([&](const auto &layout) {
    supported += (supported.empty() ? "" : ", ") + std::string(layout.family);
    for (const auto &[family, listed] : kListedModels)
      if (family == layout.family) supported += " (" + std::string(listed) + ")";
  });
  return std::invalid_argument("no supported model has this architecture (" + difference + "); supported: " +
                               supported);
}

// How a text configuration differs from a family in the sizes every one
// holds, which tell the family's target from other models of its
// architecture: the first that differs, after `matched` that agree.
struct SizeDifference final {
  size_t matched;
  std::string difference;
};
std::optional<SizeDifference> sizeDifference(NSDictionary *text, const QwenHybridLayout &target,
                                             TargetSource source) {
  const std::initializer_list<ExpectedNumber> sizes{
      {"hidden_size", target.hiddenSize},
      {"num_hidden_layers", target.layers},
      {"vocab_size", target.vocabularySize},
      {"max_position_embeddings", target.nativeContextTokens},
      {"num_attention_heads", target.attentionQueryHeads},
      {"num_key_value_heads", target.attentionKvHeads},
      {"head_dim", target.attentionHeadDimension}};
  size_t matched = 0;
  for (const ExpectedNumber &size : sizes) {
    const std::string label = std::string("text config ") + size.key;
    NSNumber *value = requireNumber(text[@(size.key)], label);
    if (value.doubleValue != size.value)
      return SizeDifference{matched, label + ": " + std::string(sourceName(source)) + " " +
                                         value.description.UTF8String + ", " + std::string(target.family) +
                                         " " + @(size.value).description.UTF8String};
    ++matched;
  }
  return std::nullopt;
}

// The target's text configuration, of its family (describeSourceModel), whose
// sizes it holds (sizeDifference). A safetensors target's config.json also
// holds the rest of what the kernels compute; a GGUF's is what the installer
// derived from the GGUF's metadata, which the GGUF planner checks
// (gguf::planImages).
void validateTextConfig(NSDictionary *text, const QwenHybridLayout &target, TargetSource source) {
  const std::string_view name = sourceName(source);
  if (const auto difference = sizeDifference(text, target, source)) throw unsupportedModel(difference->difference);
  if (source != TargetSource::Safetensors) return;
  requireNumbers(text, name, "text config",
                 {{"linear_num_key_heads", target.gdnKeyHeads},
                  {"linear_num_value_heads", target.gdnValueHeads},
                  {"linear_key_head_dim", target.gdnHeadDimension},
                  {"linear_value_head_dim", target.gdnHeadDimension},
                  {"linear_conv_kernel_dim", kGdnConvolutionTaps},
                  {"full_attention_interval", target.fullAttentionPeriod},
                  {"rms_norm_eps", SPLASH_RMS_EPSILON}});
  if (target.ffnKind == QwenFfnKind::SparseMoe)
    requireNumbers(text, name, "text config",
                   {{"num_experts", target.experts},
                    {"num_experts_per_tok", target.expertsPerToken},
                    {"moe_intermediate_size", target.expertIntermediateSize},
                    {"shared_expert_intermediate_size",
                     target.sharedExpertSlices * target.expertIntermediateSize}});
  else
    requireNumbers(text, name, "text config",
                   {{"intermediate_size", target.intermediateSize}});
  requireBooleans(text, "text config",
                  {{"attention_bias", false},
                   {"attn_output_gate", true},
                   {"tie_word_embeddings", false}});
  requireEqual(requireString(text, @"hidden_act", "text config hidden_act"),
               "silu", name, "text config hidden_act");
  requireLayerTypes(requireArray(text, @"layer_types", "text config layer_types"),
                    target, name, "text config layer_types");
  NSDictionary *rope =
      requireObject(text, @"rope_parameters", "text config rope_parameters");
  requireNumbers(rope, name, "text config rope_parameters",
                 {{"rope_theta", target.rotaryTheta},
                  {"partial_rotary_factor", 2.0 * target.rotaryPairs /
                                                target.attentionHeadDimension}});
  // Transformers also reads the rope type from the older `type` key, which
  // fine-tunes such as Ornith 1.5 still write.
  NSString *typeKey = rope[@"rope_type"] ? @"rope_type" : @"type";
  const std::string typeLabel =
      std::string("text config rope_parameters ") + typeKey.UTF8String;
  requireEqual(requireString(rope, typeKey, typeLabel), "default", name, typeLabel);
}

// The whole numbers of a JSON array, which must be `expected`, in order.
void requireWholes(NSArray *values, std::span<const uint32_t> expected, std::string_view source,
                   const std::string &label) {
  std::vector<uint32_t> found;
  for (id value in values) found.push_back(requireWhole(value, label + " " + std::to_string(found.size())));
  if (std::ranges::equal(found, expected)) return;
  const auto text = [](std::span<const uint32_t> numbers) {
    std::string list = "[";
    for (const uint32_t number : numbers) list += (list.size() > 1 ? ", " : "") + std::to_string(number);
    return list + "]";
  };
  throw std::invalid_argument(label + " mismatch: " + std::string(source) + " " + text(found) + ", runtime " +
                              text(expected));
}

// The Qwen4 architecture's text configuration: the hybrid's (validateTextConfig
// above) but attn_output_gate, which it leaves unstated (its attention is
// gated: Qwen4ExpLayout's packedFullWidth), then, where a safetensors config
// states them (a GGUF's metadata
// does, which its planner checks), its hyper-connections, its QSA indexer
// (its heads, head width, one key head, the tokens of a block and the tokens
// its blocks select), its PLE n-gram embedding (n-grams, heads, convolution,
// width, its layer by its 1-based id), and the end-of-sequence token its
// hash reads (Qwen4ExpLayout::pleEosToken).
void validateTextConfig(NSDictionary *text, const Qwen4ExpLayout &target, TargetSource source) {
  validateTextConfig(text, static_cast<const QwenHybridLayout &>(target), source);
  if (source != TargetSource::Safetensors) return;
  requireNumbers(text, sourceName(source), "text config",
                 {{"hc_count", target.hyperConnections},
                  {"hc_lowrank", target.hyperRank},
                  {"indexer_n_heads", target.indexerHeads},
                  {"indexer_head_dim", target.indexerHeadDimension},
                  {"indexer_kv_heads", 1},
                  {"indexer_compress_ratio", target.indexerBlockTokens},
                  {"indexer_budget", target.indexerTokens()},
                  {"ngram_size", target.pleNgram},
                  {"heads_per_ngram", target.pleHeadsPerNgram},
                  {"ple_conv_kernel_size", target.pleConvolutionTaps},
                  {"ple_embed_dim", target.pleWidth()},
                  {"eos_token_id", target.pleEosToken}});
  const std::array<uint32_t, 1> pleLayers{target.pleLayer + 1};
  requireWholes(requireArray(text, @"ple_layer_ids", "text config ple_layer_ids"), pleLayers, sourceName(source),
                "text config ple_layer_ids");
  // The seed its PLE hash's multipliers derive from where a checkpoint keeps
  // no hash buffers (Qwen4ExpLayout::pleSeed), where its config states one.
  if (stated(text, @"seed")) requireNumbers(text, sourceName(source), "text config", {{"seed", double(target.pleSeed)}});
}

// The layers of `mask` among `layers`, a bit each, in order.
std::vector<uint32_t> layersOf(uint64_t mask, uint32_t layers) {
  std::vector<uint32_t> result;
  for (uint32_t layer = 0; layer < layers && layer < 64; ++layer)
    if (mask >> layer & 1) result.push_back(layer);
  return result;
}

// Flint's text configuration, its config.json at the top level: the sizes
// every family's holds (sizeDifference), then the rest as the layout's
// values make them: its dense, routed and shared FFN widths, the experts a
// token takes and how its router weighs them, its leading dense layers
// (mlp_only_layers), its window, the layers that slide (layer_types) and
// those without RoPE (no_rope_layer_indices), and its stop tokens. A
// config the installer derives from a GGUF states those, as the header
// holds them; where a config states them too (the release's config.json
// does), its learned sinks, RoPE base, RMS epsilon, activation, bias-free
// attention and untied head.
void validateTextConfig(NSDictionary *text, const FlintLayout &target, TargetSource source) {
  const std::string_view name = sourceName(source);
  if (const auto difference = sizeDifference(text, target, source)) throw unsupportedModel(difference->difference);
  requireNumbers(text, name, "text config",
                 {{"intermediate_size", target.intermediateSize},
                  {"moe_intermediate_size", target.expertIntermediateSize},
                  {"shared_expert_intermediate_size", target.sharedExpertSlices * target.expertIntermediateSize},
                  {"num_experts_per_tok", target.expertsPerToken},
                  {"sliding_window", target.slidingWindow}});
  const bool sigmoid = target.moeRouter == ops::MoeRouter::SigmoidNormalized;
  requireEqual(requireString(text, @"router_score_function", "text config router_score_function"),
               sigmoid ? "sigmoid" : "softmax", name, "text config router_score_function");
  requireBooleans(text, "text config", {{"norm_topk_prob", true}});
  requireLayerTypes(requireArray(text, @"layer_types", "text config layer_types"), target, name,
                    "text config layer_types");
  std::vector<uint32_t> dense(target.leadingDenseLayers);
  std::iota(dense.begin(), dense.end(), 0u);
  requireWholes(requireArray(text, @"mlp_only_layers", "text config mlp_only_layers"), dense, name,
                "text config mlp_only_layers");
  requireWholes(requireArray(text, @"no_rope_layer_indices", "text config no_rope_layer_indices"),
                layersOf(target.unrotatedLayers, target.layers), name, "text config no_rope_layer_indices");
  requireWholes(requireArray(text, @"eos_token_id", "text config eos_token_id"), target.stopTokens.tokens(), name,
                "text config eos_token_id");
  if (text[@"softmax_type"])
    requireEqual(requireString(text, @"softmax_type", "text config softmax_type"), "learnable", name,
                 "text config softmax_type");
  if (text[@"rope_theta"]) requireNumbers(text, name, "text config", {{"rope_theta", target.rotaryTheta}});
  if (text[@"rms_norm_eps"]) requireNumbers(text, name, "text config", {{"rms_norm_eps", SPLASH_RMS_EPSILON}});
  if (text[@"hidden_act"])
    requireEqual(requireString(text, @"hidden_act", "text config hidden_act"), "silu", name, "text config hidden_act");
  for (const char *key : {"attention_bias", "tie_word_embeddings"})
    if (text[@(key)]) requireBooleans(text, "text config", {{key, false}});
}

// The mask token a DFlash2 draft of a family whose drafts choose theirs
// names (dflash_config.mask_token_id), which must be one of the target's
// reserved tokens; readDraftLayout then holds the draft to it.
uint32_t draftMaskToken(NSDictionary *draft, const QwenTargetDimensions &target) {
  NSDictionary *flash = requireObject(draft, @"dflash_config", "draft config dflash_config");
  const uint32_t token = requireWhole(flash[@"mask_token_id"], "draft config dflash_config mask_token_id");
  if (token < target.firstDraftMaskToken || token > target.lastDraftMaskToken)
    throw std::invalid_argument("draft config dflash_config mask_token_id " + std::to_string(token) +
                                " is not one of the target's reserved tokens " +
                                std::to_string(target.firstDraftMaskToken) + " to " +
                                std::to_string(target.lastDraftMaskToken));
  return token;
}

// The routed experts of a GGUF target of `target`'s family: its header's
// expert_count, which the installer derives into the config's num_experts
// (gguf.model_config), fewer than the family's in a pruned release. A count
// is served when it is at most the family's, a shape the MoE kernels route
// (ops::MoeShape: from the experts each token takes to the wide slots), and
// whole 8-column tiles of the router's float projection (GgufFloatParams);
// every start's planner holds the header and each expert tensor to it
// (gguf::planImages). A config without it, which an earlier release
// derived, states the family's.
uint32_t ggufRoutedExperts(NSDictionary *text, const QwenHybridLayout &target) {
  if (!text[@"num_experts"]) return target.experts;
  constexpr uint32_t routerTile = 8;
  const auto served = [&](uint32_t experts) {
    ops::MoeShape shape = target.moeBlockShape();
    shape.experts = experts;
    return experts <= target.experts && experts % routerTile == 0 && shape.valid();
  };
  const uint32_t experts = requireWhole(text[@"num_experts"], "text config num_experts");
  if (served(experts)) return experts;
  // The refusal names the counts served, from the fewest to the family's.
  uint32_t fewest = routerTile;
  while (fewest < target.experts && !served(fewest)) fewest += routerTile;
  throw unsupportedModel("text config num_experts: GGUF " + std::to_string(experts) + ", " +
                         std::string(target.family) + " a multiple of " + std::to_string(routerTile) + " from " +
                         std::to_string(fewest) + " to " + std::to_string(target.experts));
}

// An MLX target's quantization, the "quantization" object of its config.json:
// the object and each module's own entry name a format the block kernels hold
// (metal/abi/QuantFormat.h), as MLX loads it: an entry's mode is MLX's default,
// affine, unless it names another. The object states its bits and group size; a
// module's entry that omits either takes its mode's default, as MLX's
// to_quantized does: affine 4 bits in groups of 64, mxfp4 4 bits in groups of
// 32, nvfp4 4 bits in groups of 16. The images read each module's format from
// its tensors, as MLX does (model/SafetensorsImage.hpp). An entry that is not
// an object, false as MLX writes for a module it leaves unquantized, is refused
// for a module the images read only quantized (safetensors::quantizedModules:
// each projection and the head), so before any weight download; any other
// module's, such as the router's, the shared-expert gate's, GDN alpha's and
// beta's or the token table's, which the images read unquantized too, is
// accepted.
void requireMlxQuantization(NSDictionary *quantization, const QwenTargetDimensions &geometry) {
  const auto require = [](NSDictionary *entry, const std::string &label, bool module) {
    NSString *mode = entry[@"mode"] ?: @"affine";
    if (![mode isKindOfClass:[NSString class]]) throw std::invalid_argument(label + " mode must be a string");
    const bool affine = [mode isEqual:@"affine"], nvfp4 = [mode isEqual:@"nvfp4"];
    const auto number = [&](NSString *key, uint32_t modeDefault) {
      return module && !entry[key] ? modeDefault : requireWhole(entry[key], label + " " + key.UTF8String);
    };
    const uint32_t bits = number(@"bits", 4), group = number(@"group_size", affine ? 64 : nvfp4 ? 16 : 32);
    if (safetensors::mlxFormat(mode.UTF8String ?: "", bits, group) == GGUF_FMT_COUNT)
      throw std::invalid_argument(label + " is " + mode.UTF8String + " " + std::to_string(bits) +
                                  "-bit in groups of " + std::to_string(group) + "; MLX weights load as " +
                                  std::string(safetensors::kMlxAffineFormats) + ", or as " +
                                  std::string(safetensors::kMlxFloatFormats));
  };
  require(quantization, "quantization", false);
  // A module's entry is an object; the object's other values are its own.
  for (NSString *module in quantization)
    if ([quantization[module] isKindOfClass:[NSDictionary class]])
      require(quantization[module], "quantization " + std::string(module.UTF8String ?: ""), true);
  for (const std::string &module : safetensors::quantizedModules(geometry, safetensors::ModuleNames::Mlx)) {
    id entry = quantization[@(module.c_str())];
    if (entry && ![entry isKindOfClass:[NSDictionary class]])
      throw std::invalid_argument("quantization " + module +
                                  " is unquantized; Splash loads quantized MLX projections");
  }
}

// The projections a configuration names for a layer's routed experts
// (safetensors::quantizedModules' mlp.experts by transformers names) as each
// expert's own modules: the first and the last expert's stand for every
// expert's, as matching all names of 256 experts in 40 layers takes half a
// second, and the images refuse any other expert left unquantized when they
// read its tensors.
std::vector<std::string> expertProjections(const std::string &experts, const QwenTargetDimensions &geometry) {
  std::vector<std::string> names;
  for (const uint32_t expert : {0u, geometry.experts - 1})
    for (const char *projection : {"gate_proj", "up_proj", "down_proj"})
      names.push_back(experts + "." + std::to_string(expert) + "." + projection);
  return names;
}

// A Model Optimizer target's quantization, its config.json's
// quantization_config of quant_method "modelopt": each layer it quantizes, by
// its quantized_layers or else by its quant_algo for every layer its ignore
// patterns leave, holds NVFP4 in groups of 16 (NVFP4, W4A16_NVFP4) or FP8 with
// a scale per tensor (FP8), which the block kernels read weights-only, and each
// module the images read only quantized (safetensors::quantizedModules by
// transformers names, a layer's routed experts as the one layer mlp.experts, as
// quantized_layers keys them) is such a layer: a key of quantized_layers, or
// else a module no ignore pattern names, nor its experts' projections
// (expertProjections). Its activation and KV cache quantization play no part:
// the kernels read activations in bf16 and keep Splash's own KV formats.
void requireModelOptimizerQuantization(NSDictionary *quantization, const QwenTargetDimensions &geometry) {
  const auto requireAlgorithm = [](NSDictionary *entry, const std::string &label) {
    const std::string algorithm = requireString(entry, @"quant_algo", label + " quant_algo");
    if (algorithm == "FP8") return;
    if (algorithm != "NVFP4" && algorithm != "W4A16_NVFP4")
      throw std::invalid_argument(label + " is " + algorithm +
                                  "; Model Optimizer weights load as NVFP4, W4A16_NVFP4 or FP8");
    if (entry[@"group_size"] && requireWhole(entry[@"group_size"], label + " group_size") != 16)
      throw std::invalid_argument(label + " is NVFP4 in groups of " +
                                  std::to_string(requireWhole(entry[@"group_size"], label + " group_size")) +
                                  "; Model Optimizer NVFP4 loads in groups of 16");
  };
  const std::vector<std::string> required =
      safetensors::quantizedModules(geometry, safetensors::ModuleNames::Transformers);
  NSDictionary *layers = quantization[@"quantized_layers"];
  if ([layers isKindOfClass:[NSDictionary class]]) {
    for (NSString *module in layers) {
      const std::string label = "quantization_config quantized_layers " + std::string(module.UTF8String ?: "");
      if (![layers[module] isKindOfClass:[NSDictionary class]])
        throw std::invalid_argument(label + " must be an object");
      requireAlgorithm(layers[module], label);
    }
    for (const std::string &module : required)
      if (!layers[@(module.c_str())])
        throw std::invalid_argument("quantization_config leaves " + module +
                                    " unquantized; Splash loads quantized projections");
    return;
  }
  requireAlgorithm(quantization, "quantization_config");
  NSArray *ignore = quantization[@"ignore"] ?: quantization[@"exclude_modules"];
  if (ignore && ![ignore isKindOfClass:[NSArray class]])
    throw std::invalid_argument("quantization_config ignore must be an array");
  for (id entry in ignore) {
    const std::string pattern = requireText(entry, "quantization_config ignore entry");
    for (const std::string &module : required) {
      std::vector<std::string> names{module};
      if (module.ends_with(".experts"))
        std::ranges::copy(expertProjections(module, geometry), std::back_inserter(names));
      for (const std::string &name : names)
        if (!fnmatch(pattern.c_str(), name.c_str(), 0))
          throw std::invalid_argument("quantization_config leaves " + name +
                                      " unquantized; Splash loads quantized projections");
    }
  }
}

// The modules compressed-tensors names by a configuration's targets and
// ignore entries: a module's own name, a regular expression after "re:"
// matched from the start of a name (as Python's re.match), or a class, of
// which Linear is every projection's. A pattern is bounded, as parsing it
// recurses on its nesting, and so is a match (libc++ throws error_complexity
// past its step bound), so no configuration exhausts the check.
class ModuleMatcher {
public:
  static constexpr size_t kMaxPatternBytes = 512;

  ModuleMatcher(NSArray *entries, std::string label) : label_(std::move(label)) {
    for (id entry in entries) {
      const std::string text = requireText(entry, label_ + " entry");
      if (text == "Linear") {
        linear_ = true;
      } else if (text.starts_with("re:")) {
        if (text.size() > kMaxPatternBytes)
          throw std::invalid_argument(label_ + " entry exceeds " + std::to_string(kMaxPatternBytes) + " bytes");
        try {
          patterns_.emplace_back(text.substr(3));
        } catch (const std::regex_error &) {
          throw std::invalid_argument(label_ + " entry " + text + " is not a regular expression Splash reads");
        }
      } else {
        names_.insert(text);
      }
    }
  }
  [[nodiscard]] bool matches(const std::string &module) const {
    if (linear_ || names_.contains(module)) return true;
    try {
      return std::ranges::any_of(patterns_, [&](const std::regex &pattern) {
        return std::regex_search(module, pattern, std::regex_constants::match_continuous);
      });
    } catch (const std::regex_error &) {
      throw std::invalid_argument(label_ + " holds a regular expression too complex to match " + module);
    }
  }

private:
  std::string label_;
  bool linear_ = false;
  std::unordered_set<std::string> names_;
  std::vector<std::regex> patterns_;
};

// A compressed-tensors target's quantization, its config.json's
// quantization_config of quant_method "compressed-tensors" (llm-compressor's,
// as unsloth's NVFP4 releases are): each config group's weights are NVFP4
// (nvfp4-pack-quantized: float 4-bit by tensor_group in groups of 16) or FP8
// (float-quantized: float 8-bit by channel or tensor), symmetric and in their
// stored column order, and each module the images read only quantized
// (safetensors::quantizedModules by transformers names, the routed experts by
// their projections, expertProjections) is a group's target that no ignore
// entry names (ModuleMatcher). Its activation and KV cache schemes play no
// part.
void requireCompressedTensorsQuantization(NSDictionary *quantization, const QwenTargetDimensions &geometry) {
  NSDictionary *groups = quantization[@"config_groups"];
  if (![groups isKindOfClass:[NSDictionary class]] || !groups.count)
    throw std::invalid_argument("quantization_config config_groups must be a non-empty object");
  const std::string format =
      quantization[@"format"] ? requireString(quantization, @"format", "quantization_config format") : "";
  std::vector<ModuleMatcher> targets;
  for (NSString *name in groups) {
    const std::string label = "quantization_config config_groups " + std::string(name.UTF8String ?: "");
    NSDictionary *group = groups[name], *weights = nil;
    if ([group isKindOfClass:[NSDictionary class]]) weights = group[@"weights"];
    if (![weights isKindOfClass:[NSDictionary class]])
      throw std::invalid_argument(label + " weights must be an object");
    const std::string groupFormat = group[@"format"] ? requireString(group, @"format", label + " format") : format;
    const std::string type = requireString(weights, @"type", label + " weights type");
    const std::string strategy = requireString(weights, @"strategy", label + " weights strategy");
    const uint64_t bits = requireWhole(weights[@"num_bits"], label + " weights num_bits");
    const uint64_t groupSize = weights[@"group_size"] && weights[@"group_size"] != [NSNull null]
                                   ? requireWhole(weights[@"group_size"], label + " weights group_size")
                                   : 0;
    const bool nvfp4 = groupFormat == "nvfp4-pack-quantized" && type == "float" && bits == 4 &&
                       strategy == "tensor_group" && groupSize == 16;
    const bool fp8 = groupFormat == "float-quantized" && type == "float" && bits == 8 &&
                     (strategy == "channel" || strategy == "tensor");
    if (!nvfp4 && !fp8)
      throw std::invalid_argument(label + " is " + groupFormat + ": " + type + " " + std::to_string(bits) + "-bit by " +
                                  strategy + (groupSize ? " in groups of " + std::to_string(groupSize) : "") +
                                  "; compressed-tensors weights load as NVFP4 (nvfp4-pack-quantized: float 4-bit by "
                                  "tensor_group in groups of 16) or FP8 (float-quantized: float 8-bit by channel or "
                                  "tensor)");
    if ([weights[@"symmetric"] isEqual:@NO] || [weights[@"actorder"] isEqual:@"group"] ||
        [weights[@"actorder"] isEqual:@YES])
      throw std::invalid_argument(label + " is asymmetric or ordered by activation groups; Splash loads symmetric "
                                  "compressed-tensors weights in their stored column order");
    targets.emplace_back(requireArray(group, @"targets", label + " targets"), label + " targets");
  }
  NSArray *ignoreEntries = quantization[@"ignore"] ?: @[];
  if (![ignoreEntries isKindOfClass:[NSArray class]])
    throw std::invalid_argument("quantization_config ignore must be an array");
  const ModuleMatcher ignore(ignoreEntries, "quantization_config ignore");
  for (const std::string &module : safetensors::quantizedModules(geometry, safetensors::ModuleNames::Transformers)) {
    const std::vector<std::string> names =
        module.ends_with(".experts") ? expertProjections(module, geometry) : std::vector<std::string>{module};
    for (const std::string &name : names)
      if (ignore.matches(name) ||
          std::ranges::none_of(targets, [&](const ModuleMatcher &target) { return target.matches(name); }))
        throw std::invalid_argument("quantization_config leaves " + name +
                                    " unquantized; Splash loads quantized projections");
  }
}

// A safetensors target's quantization: MLX's "quantization" object, or the
// quantization_config of Model Optimizer or compressed-tensors. A checkpoint
// with none of them holds BF16 weights, or another method's that a
// transformers quantization_config states (GPTQ, AWQ, ...).
void requireQuantization(NSDictionary *config, const QwenTargetDimensions &geometry) {
  NSDictionary *mlxQuantization = config[@"quantization"];
  if ([mlxQuantization isKindOfClass:[NSDictionary class]]) return requireMlxQuantization(mlxQuantization, geometry);
  NSDictionary *quantization = config[@"quantization_config"];
  if ([quantization isKindOfClass:[NSDictionary class]]) {
    if ([quantization[@"quant_method"] isEqual:@"modelopt"])
      return requireModelOptimizerQuantization(quantization, geometry);
    if ([quantization[@"quant_method"] isEqual:@"compressed-tensors"])
      return requireCompressedTensorsQuantization(quantization, geometry);
  }
  throw std::invalid_argument("this model requires an MLX checkpoint (" + std::string(safetensors::kMlxAffineFormats) +
                              ", " + std::string(safetensors::kMlxFloatFormats) +
                              "), an NVFP4 or FP8 checkpoint of Model Optimizer or compressed-tensors, or a supported "
                              "GGUF");
}

// A DFlash2 checkpoint's config: the draft's layout. Its attention heads
// (one of their pairs, causal or not), window, convolutions and selector must
// be those the draft kernels are built for, and its block at least their
// rows; its hidden size, vocabulary, mask
// token, the finish of its logits and how it reads its target the target's;
// and the target layers it reads (target_layer_ids) some of the target's,
// ascending. Its layers, intermediate size and rotary base are its own. The
// target's values that say how it reads its target (num_target_layers,
// target_hidden_reduction, embedding_normalization, capture_final_norm) and
// the target's tokens (valid_vocab_size) it states or leaves to its target,
// as Inkling-2-Mini-DFlash2's release leaves three of them to its serving
// adapter: a config without one takes its target's, and one that states
// another is refused.
DFlashDraftLayout readDraftLayout(NSDictionary *draft, const QwenTargetDimensions &target) {
  NSArray *architectures =
      requireArray(draft, @"architectures", "draft architectures");
  if (architectures.count != 1 ||
      ![architectures[0] isEqual:@"DFlash2DraftModel"])
    throw std::invalid_argument("draft is not a DFlash2 model");
  requireNumbers(draft, "checkpoint", "draft config",
                 {{"hidden_size", target.hiddenSize},
                  {"vocab_size", target.vocabularySize},
                  {"head_dim", SPLASH_DRAFT_HEAD_DIMENSION},
                  {"sliding_window", ExecutionLimits::draftContextTokens},
                  {"rms_norm_eps", SPLASH_RMS_EPSILON}});
  // Its attention heads, a pair the kernels are built for (draftLayout
  // refuses another), and whether its block rows attend causally
  // (is_causal): RadixArk's Qwen4-35B-A3B draft's do, the incoai drafts'
  // see the whole block.
  const DraftAttentionHeads heads{
      .query = requireWhole(draft[@"num_attention_heads"], "draft config num_attention_heads"),
      .kv = requireWhole(draft[@"num_key_value_heads"], "draft config num_key_value_heads"),
      .causal = requireBoolean(draft, @"is_causal", "draft config is_causal")};
  requireBooleans(draft, "draft config",
                  {{"attention_bias", false},
                   {"tie_word_embeddings", false}});
  // What the draft kernels do not run, where a config states it: learned
  // attention sinks, Gemma's norms (1 + w), a token table of the draft's own
  // (it reads its target's rows) and a rotation of interleaved pairs (its
  // RoPE rotates each half against the other, the NeoX style).
  requireStatedBooleans(draft, "draft config",
                        {{"attention_sink_bias", false},
                         {"use_gemma_norm", false},
                         {"has_embed_tokens", false},
                         {"rope_is_neox_style", true},
                         {"is_neox_style", true}});
  // Its output vocabulary, where a config states one of its own
  // (draft_vocab_size): its target's whole vocabulary, which its selector's
  // codebooks hold.
  if (stated(draft, @"draft_vocab_size"))
    requireNumbers(draft, "checkpoint", "draft config", {{"draft_vocab_size", target.vocabularySize}});
  // The count of target layers its ids number, where its config states it
  // (num_target_layers): its target's, so that its ids name the target's
  // layers (a draft numbered by another count, such as Inkling 2's weight
  // layers beside its 48 applications, would read other rows).
  if (stated(draft, @"num_target_layers"))
    requireNumbers(draft, "checkpoint", "draft config", {{"num_target_layers", target.layers}});
  requireEqual(requireString(draft, @"hidden_act", "draft config hidden_act"),
               "silu", "checkpoint", "draft config hidden_act");
  NSDictionary *rope =
      requireObject(draft, @"rope_parameters", "draft config rope_parameters");
  requireEqual(requireString(rope, @"rope_type",
                             "draft config rope_parameters rope_type"),
               "default", "checkpoint", "draft config rope_parameters rope_type");
  // Its rotary dimensions, every one of a head's (partial_rotary_factor 1, as
  // a config may state it beside rope_parameters too), without FoPE.
  for (NSDictionary *object : {draft, rope})
    if (stated(object, @"partial_rotary_factor"))
      requireNumbers(object, "checkpoint", object == rope ? "draft config rope_parameters" : "draft config",
                     {{"partial_rotary_factor", 1.0}});
  requireStatedBooleans(rope, "draft config rope_parameters", {{"use_fope", false}});
  NSDictionary *flash =
      requireObject(draft, @"dflash_config", "draft config dflash_config");
  if (stated(flash, @"num_target_layers"))
    requireNumbers(flash, "checkpoint", "draft config dflash_config", {{"num_target_layers", target.layers}});
  requireStatedBooleans(flash, "draft config dflash_config", {{"attention_sink_bias", false}});
  // Its attention as the kernels run it, where a config names it: grouped
  // query heads (attention_mode gqa), scores scaled by the head width alone
  // (no attention_value_scale) and no projector of the target's rows beyond
  // its fc.
  if (stated(flash, @"attention_mode"))
    requireEqual(requireString(flash, @"attention_mode", "draft config dflash_config attention_mode"), "gqa",
                 "checkpoint", "draft config dflash_config attention_mode");
  for (NSString *key : {@"attention_value_scale", @"projector_type"})
    if (stated(flash, key))
      throw std::invalid_argument("draft config dflash_config " + std::string(key.UTF8String) +
                                  " is unsupported: the draft kernels run none");
  requireNumbers(flash, "checkpoint", "draft config dflash_config",
                 {{"conv_group_size", SPLASH_DRAFT_CONVOLUTION_GROUP},
                  {"conv_kernel_size", SPLASH_DRAFT_CONVOLUTION_TAPS},
                  {"selector_rank", SPLASH_DRAFT_SELECTOR_RANK},
                  {"selector_top_k", SPLASH_DRAFT_CANDIDATES},
                  {"mask_token_id", target.maskToken}});
  // Scales the draft kernels do not take, 1 where a config states them: its
  // logits' multiplier before any softcap (output_multiplier) and its token
  // rows' scale (input_embedding_scale).
  for (const char *scale : {"output_multiplier", "input_embedding_scale"})
    if (stated(flash, @(scale))) requireNumbers(flash, "checkpoint", "draft config dflash_config", {{scale, 1.0}});
  // The block it was trained to fill: the kernels' rows or more, of which a
  // cycle drafts the first (Ornith-1.5-122B's fills 16). Its weights have no
  // part of the block's length.
  if (requireWhole(flash[@"block_size"], "draft config dflash_config block_size") <
      ExecutionLimits::draftQueryRows)
    throw std::invalid_argument("draft config dflash_config block_size is less than the " +
                                std::to_string(ExecutionLimits::draftQueryRows) + " rows a cycle drafts");
  // How a target layer's output row becomes the hidden values the draft reads
  // of it, as the draft was trained (target_hidden_reduction): a
  // hyper-connected target's streams by their mean (Qwen4ExpTarget's
  // capture) or, where its family's drafts read the next layer's mix
  // (QwenTargetDimensions::draftReadsNextMix), the mix of them the next
  // layer's mixer reads; another's row as it is. A config without it states
  // its target's.
  const std::string_view reduction =
      !target.hyperConnected() ? "none" : target.draftReadsNextMix ? "next_layer_mix" : "stream_mean";
  if (stated(flash, @"target_hidden_reduction"))
    requireEqual(requireString(flash, @"target_hidden_reduction", "draft config target_hidden_reduction"),
                 reduction, "checkpoint", "draft config dflash_config target_hidden_reduction");
  // Its rows of its own tokens as they were made (embedding_normalization):
  // the token table's rows through their norm where its target's first layer
  // reads them so (QwenTargetDimensions::draftEmbeddingNorm), else as stored.
  if (stated(flash, @"embedding_normalization"))
    requireEqual(requireString(flash, @"embedding_normalization", "draft config embedding_normalization"),
                 target.draftEmbeddingNorm ? "folded_rmsnorm" : "none", "checkpoint",
                 "draft config dflash_config embedding_normalization");
  // Its head's finish, its target's (QwenTargetDimensions::logitSoftcap and
  // vocabularyTokens): the softcap, which its selector's scores take after
  // their edges (selector_softcap_mode after_correction, the one placement
  // the selector runs), stated where its target has one; and its tokens
  // (valid_vocab_size).
  if (target.logitSoftcap != 0.0F || stated(flash, @"final_logit_softcapping")) {
    requireNumbers(flash, "checkpoint", "draft config dflash_config",
                   {{"final_logit_softcapping", target.logitSoftcap}});
    requireEqual(requireString(flash, @"selector_softcap_mode", "draft config selector_softcap_mode"),
                 "after_correction", "checkpoint", "draft config dflash_config selector_softcap_mode");
  }
  if (stated(flash, @"valid_vocab_size"))
    requireNumbers(flash, "checkpoint", "draft config dflash_config", {{"valid_vocab_size", target.tokens()}});
  // The ids of the rows it reads (QwenTargetDimensions::draftReadsLayerInputs):
  // a target layer's output rows, or the rows passed into a layer, the id
  // past the target's layers its final norm's rows, whether it reads them
  // (capture_final_norm).
  NSArray *ids = requireArray(flash, @"target_layer_ids", "draft config target_layer_ids");
  std::vector<uint32_t> targetLayers;
  for (id value : ids) {
    targetLayers.push_back(
        requireWhole(value, "draft config target_layer_ids " + std::to_string(targetLayers.size())));
    if (targetLayers.back() >= target.draftReadableLayers())
      throw std::invalid_argument(target.draftReadsNextMix
                                      ? "draft config target_layer_ids names the target's last layer or past it, "
                                        "which no next layer's mix follows"
                                      : "draft config target_layer_ids names a layer past the target's");
  }
  const bool finalNorm = !targetLayers.empty() && targetLayers.back() == target.layers;
  if (stated(flash, @"capture_final_norm"))
    requireBooleans(flash, "draft config dflash_config", {{"capture_final_norm", finalNorm}});
  const DFlashDraftLayout layout =
      draftLayout(target.hiddenSize, target.vocabularySize,
                  requireWhole(draft[@"num_hidden_layers"], "draft config num_hidden_layers"),
                  requireWhole(draft[@"intermediate_size"], "draft config intermediate_size"),
                  requireNumber(rope[@"rope_theta"], "draft config rope_parameters rope_theta").floatValue,
                  targetLayers, heads);
  // Every layer slides (layer_types), as the draft kernels attend each
  // layer's window (sliding_window) alone: a full layer read as sliding
  // drafts from keys it was not trained on, and decodes slower.
  requireLayerTypes(requireArray(draft, @"layer_types", "draft config layer_types"), layout.layers,
                    [](uint32_t) { return @"sliding_attention"; }, "checkpoint", "draft config layer_types");
  return layout;
}

// The vision tower's config, config.json's vision_config, which the
// installer derives from a GGUF's mmproj too: the tower the layout describes,
// over RGB patches of two frames, without deepstack layers.
void validateVisionConfig(NSDictionary *vision, const ops::VisionLayout &layout,
                          TargetSource source) {
  requireNumbers(vision, sourceName(source), "vision config",
                 {{"depth", layout.depth},
                  {"hidden_size", layout.hiddenSize},
                  {"num_heads", layout.heads},
                  {"intermediate_size", layout.intermediateSize},
                  {"out_hidden_size", layout.outputHiddenSize},
                  {"patch_size", layout.patchSize},
                  {"spatial_merge_size", layout.spatialMerge},
                  {"temporal_patch_size", 2},
                  {"in_channels", ops::kImageChannels},
                  {"num_position_embeddings", layout.positionGridSide * layout.positionGridSide}});
  requireEqual(requireString(vision, @"hidden_act", "vision config hidden_act"), "gelu_pytorch_tanh",
               sourceName(source), "vision config hidden_act");
  if (requireArray(vision, @"deepstack_visual_indexes", "vision config deepstack_visual_indexes").count)
    throw std::invalid_argument("vision deepstack layers are unsupported");
}

// The descriptor, named name, of an upstream model of the family its text
// config's model type names, from the source formats its record names, with
// each config checked: the target's, as those formats require, its vision
// tower's, and its DFlash2 draft's, whose layout it reads (readDraftLayout),
// unless draft is nil. A GGUF MoE target has the routed experts its config
// states (ggufRoutedExperts).
ModelDescriptor describeSourceModel(std::string name, std::string_view targetFormat,
                                    std::string_view visionFormat, NSDictionary *config,
                                    NSDictionary *draft) {
  // A family whose config is flat (flatConfig) holds its text model's keys
  // in the config itself, which then names its model type.
  bool flat = false;
  forEachFamily([&](const auto &layout) {
    flat = flat || (layout.flatConfig && [config[@"model_type"] isEqual:@(std::string(layout.modelType).c_str())]);
  });
  NSDictionary *text = flat ? config : config[@"text_config"];
  if (![text isKindOfClass:[NSDictionary class]]) throw unsupportedModel("its config has no text_config");
  const auto type = requireString(text, @"model_type", "text model type");
  TargetSource targetSource;
  // "mlx-affine" names every safetensors target, as installations record it.
  if (targetFormat == "mlx-affine") targetSource = TargetSource::Safetensors;
  else if (targetFormat == "gguf") targetSource = TargetSource::Gguf;
  else throw std::invalid_argument("unsupported target source format: " + std::string(targetFormat));
  // The family of the model type whose sizes the config holds, as
  // Qwen3.6-35B-A3B's and Qwen3.5-122B-A10B's tell those two apart; of none,
  // the refusal names how it differs from the one it matches furthest.
  std::optional<TargetLayout> target;
  std::optional<SizeDifference> nearest;
  forEachFamily([&](const auto &layout) {
    if (!readsModelType(layout, type) || layout.flatConfig != flat || target) return;
    auto difference = sizeDifference(text, layout, targetSource);
    if (!difference) target = layout;
    else if (!nearest || difference->matched > nearest->matched) nearest = std::move(difference);
  });
  if (!target) throw unsupportedModel(nearest ? nearest->difference : "text model type " + type);
  VisionSource visionSource;
  if (visionFormat == "none") visionSource = VisionSource::None;
  else if (visionFormat == "safetensors") visionSource = VisionSource::Safetensors;
  else if (visionFormat == "gguf") visionSource = VisionSource::Gguf;
  else throw std::invalid_argument("unsupported vision source format: " + std::string(visionFormat));
  // Without a draft config the descriptor names the family but has no draft
  // (inspectSourceConfiguration), and is not valid; a model root always
  // holds its draft's.
  DFlashDraftLayout dflashLayout;
  std::visit([&](auto &layout) {
    if (targetSource == TargetSource::Safetensors && !layout.loadsSafetensors)
      throw std::invalid_argument(std::string(layout.family) + " loads from a GGUF only");
    validateTextConfig(text, layout, targetSource);
    if (targetSource == TargetSource::Safetensors) requireQuantization(config, layout);
    if (targetSource == TargetSource::Gguf && layout.ffnKind == QwenFfnKind::SparseMoe)
      layout.experts = ggufRoutedExperts(text, layout);
    if (draft && layout.draftChoosesMaskToken()) layout.maskToken = draftMaskToken(draft, layout);
    if (draft) dflashLayout = readDraftLayout(draft, layout);
  }, *target);
  ModelDescriptor result = makeModelDescriptor(std::move(name), *target, dflashLayout,
                                               {.outputHiddenSize = std::visit(
                                                    [](const auto &layout) { return layout.hiddenSize; }, *target)},
                                               targetSource, visionSource);
  if (result.hasVision())
    validateVisionConfig(requireObject(config, @"vision_config", "vision config"), result.vision,
                         result.targetSource);
  return result;
}

// The attention of a target whose full-attention layers select blocks (a
// block indexer): a verify row attends its top blocks, and a row whose
// history holds no more than those attends it all, through its page table.
// None for a target whose rows attend every token.
std::optional<SparseKvShape> sparseKvShape(const QwenHybridLayout &layout) {
  if (layout.kvLayout().reads != kv::Reads::SelectedBlocks) return std::nullopt;
  return SparseKvShape{.blockTokens = layout.indexerBlockTokens,
                       .selectedBlocks = layout.indexerTopBlocks,
                       .verifyRows = ExecutionLimits::targetVerifyRows,
                       .denseHistoryTokens = layout.indexerTokens()};
}

} // namespace

ModelDescriptor makeModelDescriptor(std::string name, TargetLayout target,
                                    DFlashDraftLayout draft,
                                    ops::VisionLayout vision,
                                    TargetSource targetSource,
                                    VisionSource visionSource) {
  ModelDescriptor result;
  result.name = std::move(name);
  result.target = target;
  result.draft = draft;
  result.vision = vision;
  result.targetSource = targetSource;
  result.visionSource = visionSource;
  std::visit(
      [&](const auto &layout) {
        result.capabilities = {layout.vocabularySize,
                               layout.nativeContextTokens, sparseKvShape(layout)};
        result.targetKvLayout = layout.kvLayout();
        result.stateLayout = {layout.gdnStateLayout(), draft.stateLayout()};
      },
      target);
  return result;
}

bool ModelDescriptor::valid() const noexcept {
  if (name.empty() || targetSource == TargetSource{} || visionSource == VisionSource{} ||
      !capabilities.vocabularySize ||
      !capabilities.maximumContextTokens ||
      !targetKvLayout.valid() || !stateLayout.valid() ||
      stateLayout.draft != draft.stateLayout() ||
      vision.outputHiddenSize != draft.hiddenSize) {
    return false;
  }
  return std::visit(
      [&](const auto &layout) {
        return layout.vocabularySize == capabilities.vocabularySize &&
               layout.servedContextTokens(ropeScaling) ==
                   capabilities.maximumContextTokens &&
               // YaRN stretches the native window, at most to the family's
               // YaRN window.
               (!ropeScaling.yarn() ||
                (ropeScaling.originalContextTokens == layout.nativeContextTokens &&
                 capabilities.maximumContextTokens <= layout.yarnContextTokens)) &&
               capabilities.sparseKv == sparseKvShape(layout) &&
               (!capabilities.sparseKv || capabilities.sparseKv->blockTokens == SPLASH_ATTENTION_BLOCK_TOKENS) &&
               layout.hiddenSize == draft.hiddenSize &&
               draft.targetLayerCount && draft.targetLayerCount <= ExecutionLimits::maximumDraftTargetLayers &&
               draft.targetLayers[draft.targetLayerCount - 1] < layout.layers &&
               // A family whose drafts choose the mask token holds its draft's.
               (!layout.draftChoosesMaskToken() ||
                (layout.maskToken >= layout.firstDraftMaskToken && layout.maskToken <= layout.lastDraftMaskToken)) &&
               layout.kvLayout() == targetKvLayout &&
               layout.gdnStateLayout() == stateLayout.target;
      },
      target);
}

ModelDescriptor servedFor(ModelDescriptor model, uint32_t contextTokens) {
  if (model.ropeScaling.yarn())
    throw std::invalid_argument("the target's RoPE is already scaled");
  std::visit(
      [&](const auto &layout) {
        if (contextTokens <= layout.nativeContextTokens)
          return;
        if (contextTokens > layout.yarnContextTokens)
          throw std::invalid_argument(
              std::string(layout.family) + " serves at most " +
              std::to_string(layout.maximumContextTokens()) + " tokens of context");
        model.ropeScaling = {.factor = static_cast<double>(contextTokens) / layout.nativeContextTokens,
                             .originalContextTokens = layout.nativeContextTokens};
        model.capabilities.maximumContextTokens = layout.servedContextTokens(model.ropeScaling);
      },
      model.target);
  return model;
}

std::vector<FamilyFacts> familyFacts() {
  std::vector<FamilyFacts> facts;
  forEachFamily([&](const auto &layout) {
    facts.push_back({.family = layout.family,
                     .experts = layout.ffnKind == QwenFfnKind::SparseMoe,
                     .recurrentState = layout.gdnStateLayout().layers > 0,
                     .pleTable = layout.pleNgram > 0,
                     .sparseKv = sparseKvShape(layout).has_value(),
                     .denseFfn = layout.ffnKind == QwenFfnKind::Dense,
                     .contextTokens = layout.nativeContextTokens,
                     .maximumContextTokens = layout.maximumContextTokens()});
  });
  return facts;
}

ModelDescriptor inspectModelRoot(const std::filesystem::path &root) {
  @autoreleasepool {
    std::string sourceIdentity;
    NSDictionary *record = readObject(root / "model.json", "resolved model", &sourceIdentity);
    requireNumbers(record, "assembly", "model record", {{"version", 1}});
    std::string name = requireString(record, @"model", "model name");
    const std::string targetFormat = requireString(record, @"target_format", "target format");
    const std::string visionFormat = requireString(record, @"vision_format", "vision format");
    NSDictionary *config = readObject(root / "config.json", "upstream model config");
    // Every family decodes with its DFlash2 draft, in draft/.
    if (!std::filesystem::exists(root / "draft"))
      throw std::invalid_argument("the model's root holds no draft/ for its DFlash2 draft");
    NSDictionary *draft = readObject(root / "draft" / "config.json", "draft config");
    ModelDescriptor result = describeSourceModel(std::move(name), targetFormat, visionFormat, config, draft);
    result.sourceIdentity = std::move(sourceIdentity);
    if (!result.valid()) throw std::invalid_argument("incompatible target and draft model");
    return result;
  }
}

std::string_view inspectSourceConfiguration(std::string_view targetFormat, std::string_view visionFormat,
                                            const std::filesystem::path &config,
                                            const std::optional<std::filesystem::path> &ggufHeaders,
                                            const std::optional<std::filesystem::path> &draft) {
  @autoreleasepool {
    NSDictionary *target = readObject(config, "upstream model config");
    NSDictionary *checkpoint = draft ? readObject(*draft, "draft config") : nil;
    // Unnamed: the record names an installation, which this precedes.
    const ModelDescriptor descriptor = describeSourceModel({}, targetFormat, visionFormat, target, checkpoint);
    if (descriptor.targetSource == TargetSource::Gguf) {
      if (!ggufHeaders) throw std::invalid_argument("a GGUF target is checked with its headers");
      const OpenGguf headers(findTargetGgufs(*ggufHeaders), GgufContents::Headers);
      std::visit(
          [&](const auto &layout) {
            static_cast<void>(gguf::planImages(headers.file(), layout.ggufArchitecture, layout));
          },
          descriptor.target);
    }
    return descriptor.family();
  }
}

} // namespace splash::model
