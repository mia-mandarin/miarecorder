"""Reads sentences aloud with VoxCPM2 in the voice of a reference recording.

usage: voice_worker.py <model directory>
Takes one JSON request per line, {"text", "reference", "output"}, writes a 16-bit WAV to "output" and answers
with one JSON line, {"seconds"} or {"error"}. Prints {"ready": true} once loaded and exits when its input closes.
"""
import json
import math
import re
import sys
import wave
import zlib
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import numpy as np
from mlx_audio.tts.models.voxcpm2 import Model, ModelArgs
from tokenizers import Tokenizer


# What is said in every reference recording. Continuing from it keeps the start of a sentence clear.
REFERENCE_TEXT = (
    "Did you know that in Chinese, you can use different measure words for the same thing, "
    "and each one creates a different picture in your mind? "
)
STEPS_PER_SECOND = 6.25
ATTEMPTS = 3


class TextTokenizer:
    def __init__(self, path):
        self.tokenizer = Tokenizer.from_file(str(path))

    def tokenize(self, text):
        return self.tokenizer.encode(text, add_special_tokens=False).tokens

    def convert_tokens_to_ids(self, tokens):
        unknown = self.tokenizer.token_to_id("<unk>")
        ids = (self.tokenizer.token_to_id(token) for token in tokens)
        return [unknown if i is None else i for i in ids]


def load(directory):
    config = json.loads((directory / "config.json").read_text())
    config["model_path"] = str(directory)
    model = Model(ModelArgs.from_dict(config))
    weights = model.sanitize(mx.load(str(directory / "model.safetensors")))
    quantization = config["quantization"]
    nn.quantize(
        model,
        group_size=quantization["group_size"],
        bits=quantization["bits"],
        class_predicate=lambda path, module: hasattr(module, "to_quantized") and f"{path}.scales" in weights,
    )
    model.load_weights(list(weights.items()), strict=False)
    model.eval()
    mx.eval(model.parameters())
    model.tokenizer = TextTokenizer(directory / "tokenizer.json")
    return model


def read_reference(path, rate):
    with wave.open(path) as f:
        assert (f.getframerate(), f.getnchannels(), f.getsampwidth()) == (rate, 1, 2), "unexpected reference format"
        samples = np.frombuffer(f.readframes(f.getnframes()), dtype=np.int16)
    return samples.astype(np.float32) / 32768


def encode_reference(model, path):
    """Returns the recording as the model hears it, padded at the end and at the start."""
    config = model.args.audio_vae_config
    samples = read_reference(path, config.sample_rate)
    output_rate = config.out_sample_rate
    config.out_sample_rate = config.sample_rate  # else the samples are taken to be at the output rate
    try:
        encoded = {side: model._encode_wav(samples, padding_mode=side) for side in ("right", "left")}
    finally:
        config.out_sample_rate = output_rate
    mx.eval(encoded)
    return encoded


def read(model, text, reference):
    """Reads the text, again if the model rambled on or broke off, which it does once in a while."""
    units = len(re.findall(r"[^\W\d_\u4e00-\u9fff]+|[\d\u4e00-\u9fff]", text))
    shortest, longest = 0.1 * units, 1.5 + 0.7 * units
    for attempt in range(ATTEMPTS):
        mx.random.seed(zlib.crc32(text.encode()) + attempt)
        result = next(model.generate(
            text=text, ref_audio=reference, prompt_audio=reference, prompt_text=REFERENCE_TEXT,
            max_tokens=math.ceil(longest * STEPS_PER_SECOND) + 1,
        ))
        if shortest <= result.samples / result.sample_rate <= longest:
            return np.clip(np.array(result.audio.astype(mx.float32)), -1, 1), result.sample_rate
    raise ValueError("no usable reading")


def main():
    model = load(Path(sys.argv[1]))
    references = {}
    print(json.dumps({"ready": True}), flush=True)

    for line in sys.stdin:
        try:
            request = json.loads(line)
            path = request["reference"]
            if path not in references:
                references[path] = encode_reference(model, path)
            encode = model._encode_wav
            model._encode_wav = lambda _, padding_mode: references[path][padding_mode]
            try:
                samples, rate = read(model, request["text"], path)
            finally:
                model._encode_wav = encode
            with wave.open(request["output"], "wb") as f:
                f.setnchannels(1)
                f.setsampwidth(2)
                f.setframerate(rate)
                f.writeframes((samples * 32767).astype("<i2").tobytes())
            answer = {"seconds": len(samples) / rate}
        except Exception as error:
            answer = {"error": f"{type(error).__name__}: {error}"}
        print(json.dumps(answer), flush=True)


main()
