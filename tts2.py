import json, os, torch, torchaudio as ta
torch.set_num_threads(os.cpu_count() or 4)
from chatterbox.mtl_tts import ChatterboxMultilingualTTS
m = ChatterboxMultilingualTTS.from_pretrained(device='cpu')
out = json.load(open('out/durations.json')) if os.path.exists('out/durations.json') else {}
for lang, f in [('en', 'lines.json'), ('fr', 'lines_fr.json')]:
    for key, txt in json.load(open(f)):
        torch.manual_seed(7)
        w = m.generate(txt, language_id=lang, exaggeration=0.55, cfg_weight=0.45, temperature=0.75)
        p = f'out/cb_{lang}_{key}.wav'; ta.save(p, w, m.sr); out[f'cb_{lang}_{key}'] = w.shape[-1] / m.sr; print(p, out[f'cb_{lang}_{key}'], flush=True)
json.dump(out, open('out/durations.json', 'w'), indent=1)
