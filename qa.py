import json, glob
from faster_whisper import WhisperModel
m = WhisperModel('small', device='cpu', compute_type='int8'); R = {}
for f in sorted(glob.glob('out/cb_*.wav')) + sorted(glob.glob('out/af_heart_*.wav')):
    lang = 'fr' if '_fr_' in f else 'en'
    segs, _ = m.transcribe(f, language=lang, beam_size=5)
    R[f] = ' '.join(s.text.strip() for s in segs); print(f, '→', R[f], flush=True)
json.dump(R, open('out/qa.json', 'w'), indent=1, ensure_ascii=False)
