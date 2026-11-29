import json, soundfile as sf
from kokoro_onnx import Kokoro
k = Kokoro('kokoro-v1.0.onnx', 'voices-v1.0.bin'); out = json.load(open('out/durations.json'))
for key, txt in json.load(open('lines_fr.json')):
    s, sr = k.create(txt, voice='ff_siwis', speed=1.05, lang='fr-fr'); sf.write(f'out/ff_siwis_{key}.wav', s, sr); out[f'ff_siwis_{key}'] = len(s) / sr
json.dump(out, open('out/durations.json', 'w'), indent=1)
