"""Write one Piper WAV per invocation, with CPU bounded for concurrent ASR."""
import io
import json
import sys
import wave

import onnxruntime
from piper import PiperVoice
from piper.config import PiperConfig, SynthesisConfig

model, length_scale = sys.argv[1:]
with open(model + ".json", encoding="utf-8") as config_file:
    config = PiperConfig.from_dict(json.load(config_file))

options = onnxruntime.SessionOptions()
options.intra_op_num_threads = 2
options.inter_op_num_threads = 1
options.add_session_config_entry("session.intra_op.allow_spinning", "0")
session = onnxruntime.InferenceSession(
    model, sess_options=options, providers=["CPUExecutionProvider"]
)
voice = PiperVoice(session=session, config=config)

result = io.BytesIO()
with wave.open(result, "wb") as wav:
    voice.synthesize_wav(
        sys.stdin.read(), wav, SynthesisConfig(length_scale=float(length_scale))
    )
sys.stdout.buffer.write(result.getbuffer())
