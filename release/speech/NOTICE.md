# Parakeet Ultra speech recognition model

NVIDIA developed Parakeet TDT 0.6B v3. Moondream post-trained it as Parakeet Ultra. FluidInference converted that checkpoint to Core ML, including an int8 encoder. Vapor distributes the existing conversion byte for byte. The model and its source cards carry the Creative Commons Attribution 4.0 International license. [License and terms](https://creativecommons.org/licenses/by/4.0/)

- [FluidInference Core ML model and conversion notes](https://huggingface.co/FluidInference/parakeet-ultra-coreml/blob/95eaa59a39d4394f047a4dc5cce480388a60d1b6/README.md)
- [Moondream Parakeet Ultra model card](https://huggingface.co/moondream/parakeet-ultra/blob/73175eb7aeb0d82f1e2a6b53b3aabc10a90bcd0b/README.md)
- [NVIDIA Parakeet TDT 0.6B v3 model card and governing terms](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3/blob/541d1f99c6b0c3cd0b11a95167540bb8edefd82b/README.md)

The release includes the source cards, their credits and notices, and a manifest mapping the 19 files to their original paths, byte counts and SHA-256 digests.
