#pragma once

// The finish of a head's fp32 logits, which a model whose head states one
// runs after its vocabulary projection (upstream's logit finish). The
// fork's Qwen targets do not run it yet: only the values are read, by the
// layouts' logitFinish() (model/QwenHybridLayout.hpp).

#include <cstdint>

namespace splash::ops {

// A head's finish by its values: softcap c (0: none) and the `tokens`
// tokens the head projects, of the vocabulary rows it computes.
struct LogitFinishValues final {
  float softcap = 0.0f;
  uint32_t tokens = 0;
};

} // namespace splash::ops