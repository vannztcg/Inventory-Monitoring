import json, soundfile as sf
from kokoro_onnx import Kokoro
k = Kokoro('kokoro-v1.0.onnx', 'voices-v1.0.bin')
L = json.load(open('lines.json')); out = {}
for v in ['af_heart', 'am_michael', 'af_bella']:
    for key, txt in L:
        s, sr = k.create(txt, voice=v, speed=1.05, lang='en-us')
        sf.write(f'out/{v}_{key}.wav', s, sr); out[f'{v}_{key}'] = len(s) / sr
json.dump(out, open('out/durations.json', 'w'), indent=1); print(out)
