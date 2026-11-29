import json, os, re, difflib, torch, torchaudio as ta
torch.set_num_threads(os.cpu_count() or 4)
from chatterbox.mtl_tts import ChatterboxMultilingualTTS
from faster_whisper import WhisperModel
m = ChatterboxMultilingualTTS.from_pretrained(device='cpu'); W = WhisperModel('small', device='cpu', compute_type='int8')
norm = lambda s: re.sub(r'[^a-z0-9àâçéèêëîïôûùüÿœ ]', ' ', s.lower().replace('-', ' ')).split()
def score(ref, hyp):
    r, h = norm(ref), norm(hyp); sm = difflib.SequenceMatcher(None, r, h)
    return sm.ratio() - 0.04 * max(0, len(h) - len(r))
rep = {}
for lang, f in [('en', 'lines.json'), ('fr', 'lines_fr.json')]:
    for key, txt in json.load(open(f)):
        best = None
        for seed in (1, 2, 3, 4):
            torch.manual_seed(seed)
            w = m.generate(txt, language_id=lang, exaggeration=0.5, cfg_weight=0.5, temperature=0.6)
            p = f'out/take_{lang}_{key}_{seed}.wav'; ta.save(p, w, m.sr)
            hyp = ' '.join(s.text.strip() for s in W.transcribe(p, language=lang, beam_size=5)[0])
            sc = score(txt, hyp); print(lang, key, seed, round(sc, 3), hyp, flush=True)
            if not best or sc > best[0]: best = (sc, p, hyp)
        os.replace(best[1], f'out/best_{lang}_{key}.wav'); rep[f'{lang}_{key}'] = {'score': round(best[0], 3), 'heard': best[2], 'text': txt}
for f in os.listdir('out'):
    if f.startswith('take_'): os.remove('out/' + f)
json.dump(rep, open('out/best.json', 'w'), indent=1, ensure_ascii=False)
