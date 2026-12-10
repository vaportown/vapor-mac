# English keyword spotting model

NVIDIA developed Parakeet-TDT-CTC-110M. FluidInference converted it to Apple Core ML. Vapor redistributes the conversion’s unmodified MelSpectrogram and AudioEncoder models, tokenizer, and vocabulary for local keyword scoring.

NVIDIA identifies the original weights as CC BY 4.0. The conversion’s model card lists CC BY 4.0 in its metadata and Apache 2.0 for the conversion in its license section. This distribution includes the original cards and both license texts alongside the model files. NVIDIA and FluidInference retain their respective credits.

The original relative paths, packaged asset names, sizes and SHA-256 digests appear in `model.json`. The `README.md` and `NVIDIA.md` assets reproduce the conversion and original model cards.

- [NVIDIA Parakeet-TDT-CTC-110M](https://huggingface.co/nvidia/parakeet-tdt_ctc-110m/tree/431a349f3051ab85c22b9b7a2741b5fe77065665)
- [FluidInference Core ML conversion](https://huggingface.co/FluidInference/parakeet-ctc-110m-coreml/tree/accdafd8cf8a2ff1cabe3c11e54416b405d409aa)
- [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) and [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0)
