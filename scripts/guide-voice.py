"""Makes the recordings of the guide track's voice, packages/session/voice. Only needed for new phrases: add them here and to
GUIDE_BANK in packages/session/guide_bank.blood, then

  uv run --with kokoro-onnx --with soundfile scripts/guide-voice.py MODEL VOICES packages/session/voice

MODEL and VOICES are kokoro-v1.0.onnx and voices-v1.0.bin of https://github.com/thewh1teagle/kokoro-onnx/releases/tag/model-files-v1.0
Not a voice of macOS: Apple's licence does not let them be given to others.
"""
import numpy as np, soundfile as sf, os, sys
from kokoro_onnx import Kokoro
N="One Two Three Four Five Six Seven Eight Nine Ten Eleven Twelve".split()
items={str(i+1):N[i] for i in range(12)}
for b,n in [("Verse",6),("Chorus",4),("Pre-Chorus",3),("Bridge",3),("Hook",3),("Interlude",2)]:
    items[b]=b.replace("-"," ")
    for i in range(1,n+1): items[f"{b} {i}"]=f"{b.replace('-',' ')} {N[i-1].lower()}"
for w in ["Intro","Post-Chorus","Refrain","Solo","Guitar Solo","Keyboard Solo","Bass Solo","Drum Solo","Instrumental","Break","Breakdown","Build","Drop","Rap","Riff","Groove","Theme","Tag","Vamp","Turnaround","Outro","Ending","Coda","Last Chorus","Final Chorus","Half Time","Double Time","Key Change","Last Time","Repeat","All In","Drums In","Band In","Hold","Stop","Next Section"]:
    items[w]=w.replace("-"," ")
for l in "ABCD": items[f"{l} Section"]=f"{l} section"
over={"Outro":"Outtro","Coda":"Coda"}
items.update({k:v for k,v in over.items()})
k=Kokoro(sys.argv[1],sys.argv[2])
voice="am_michael"; out=sys.argv[3]; os.makedirs(out,exist_ok=True)
for name,text in items.items():
    a,sr=k.create(text+("." if not name.isdigit() else "!"),voice=voice,speed=1.25 if name.isdigit() else 1.05,lang="en-us")
    a=np.asarray(a,dtype=np.float64).squeeze()
    p=np.abs(a).max()
    # Cut to the voice, so that a word begins on its beat.
    hop=sr//200; env=np.array([np.abs(a[i:i+hop]).max() for i in range(0,len(a),hop)])
    on=np.nonzero(env>p*0.03)[0]; s=max(0,on[0]*hop-int(.005*sr)); e=min(len(a),(on[-1]+1)*hop+int(.03*sr)); a=a[s:e]
    f=int(.003*sr); a[:f]*=np.linspace(0,1,f); g=int(.025*sr); a[-g:]*=np.linspace(1,0,g)
    # All equally loud.
    act=a[np.abs(a)>np.abs(a).max()*.05]; a*=10**(-17/20)/np.sqrt((act**2).mean())
    pk=np.abs(a).max()
    if pk>.85: a*=.85/pk
    sf.write(f"{out}/{name}.wav",a.astype(np.float32),sr,subtype="PCM_16")
    print(f"{name}\t{len(a)/sr:.2f}\t{np.abs(a).max():.2f}")
