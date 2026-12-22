"""Asuna's RVC voice-conversion package.

infer  - the warm voice converter: loads the RVC model once, then converts
         piper WAV bytes into Asuna's voice.
assets - where the model, the FAISS index and the HuBERT/rmvpe weights live,
         and the first-run download of the weights.

The neural-network modules under _rvc/ are trimmed copies of the MIT-licensed
RVC inference code (see _rvc/LICENSE).
"""
