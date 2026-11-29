#include "Passes.hpp"

namespace optimization {

// Defined next to each pass, which is local to its file.
void registerUnrollPass();
void registerTilingPass();
void registerFusionPass();
void registerFissionPass();
void registerPrefetchPass();
void registerDCEPipeline();
void registerInlinePass();
void registerLICMPass();
void registerCanonicalizePipeline();
void registerTestCanonicalLoopsPass();
void registerCSEPass();
void registerConstantFoldingPass(); 
void registerConstantPropagationPass();
void registerMem2RegPass();
void registerFastMathPass();
void registerVectorizePass();

void registerSmrPasses() {
  registerUnrollPass();
  registerTilingPass();
  registerFusionPass();
  registerFissionPass();
  registerPrefetchPass();
  registerDCEPipeline();
  registerInlinePass();
  registerLICMPass();
  registerCanonicalizePipeline();
  registerTestCanonicalLoopsPass();
  registerCSEPass();
  registerConstantFoldingPass();
  registerConstantPropagationPass();
  registerMem2RegPass();
  registerFastMathPass();
  registerVectorizePass();
}

} // namespace optimization
