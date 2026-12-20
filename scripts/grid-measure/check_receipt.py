# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Cross-validate the whole action sequence. Never write raw output from XCTest."""
from math import isfinite
import base64,json,re
rapid=[6,12,48,24,12,36,0,48,66,48,72,15,0,6,12,0,66,0,72,0,240,720,672,768,864,768,144,0]
distance=[48*y for y in [*range(1,97),*range(95,-1,-1)]]
required=set('phase cpu wall memory y clipY contrast selected positions visible columns bodies rebound active prepared invoked deferred edited late painted ax'.split())
def decode(output):
    lines=[s[17:] for s in output.splitlines() if s.startswith('GridSweepReceipt ')]
    assert len(lines)==1 and len(lines[0])<=180000
    x=json.loads(base64.b64decode(lines[0],validate=True))
    assert type(x)==dict and x.keys()==set('name mode width updates steps'.split())
    assert x['mode'] in ('original','prior') and x['name'] in ('distance','reversal','edit','summary','paint','voice')
    assert type(x['width'])==int and x['width'] in (960,1280,1920) and type(x['updates'])==int
    assert type(x['steps'])==list and 1<=len(x['steps'])<=200
    for step in x['steps']:
        assert type(step)==dict and step.keys()==required
        for k,v in step.items():
            if k=='phase':
                assert re.fullmatch(r'grid|reply|settled|open|close|withdraw|returning|(?:wheel|edit|slide|summary)[0-9]{1,3}',v)
            elif k=='selected':
                assert type(v)==bool
            elif k in {'cpu','wall','memory','y','clipY','contrast'}:
                assert type(v) in (float,int) and isfinite(v) and abs(v)<200_000
            else:
                assert type(v)==int and 0<=v<10_000
    return x

def validate(x,mode,name,width):
    assert x['mode']==mode and x['name']==name and x['width']==width
    assert x['updates']=={'distance':16,'edit':3}.get(name,2)
    seq=x['steps']
    if name=='edit':
        expected=['edit'+str(i) for i in range(8)]+['wheel0','wheel1','edit8','wheel2','edit9','wheel3','wheel4','wheel5','edit10','wheel6','edit11','returning','withdraw','wheel7','wheel8']
    else:
        travel=distance if name=='distance' else rapid
        expected=['wheel'+str(i) for i in range(len(travel))]
    pre=['grid']
    if name=='summary':
        pre+=['summary0','slide0',*['summary'+str(i) for i in range(1,7)],'slide1','slide2','summary7','slide3']
        slide=[s['y'] for s in seq if s['phase'].startswith('slide')]
        assert len(slide)==4 and slide[0]>48 and slide==[slide[0],0,slide[0],0]
    assert [s['phase'] for s in seq]==pre+['open','reply']+expected+['settled','close']
    assert seq[0]['positions']==seq[-1]['positions']
    assert seq[0]['positions']>seq[len(pre)]['positions']
    for s in seq:
        phase=s['phase']
        assert s['selected']==(phase not in [*pre,'close'])
        assert 0<s['cpu']<10000 and 0<s['wall']<12000 and s['memory']>0
        assert 0<s['columns']<=12 and 0<s['visible']<=s['active']<=s['positions']<=100
        assert 0<=s['late']<=s['prepared']<=s['active']
        assert s['cpu']<=s['wall']+1.0
        assert s['positions']>=s['rebound'] and s['invoked']>=s['deferred'] and s['bodies']>=s['edited']
        if mode=='original':
            assert s['deferred']==0 and s['active']==s['positions']
        if name=='voice':assert s['ax']==100
        else:assert s['ax']==0
        if name=='paint':assert s['painted']>0 and s['contrast']>0.35
        else:assert s['painted']==s['contrast']==0
        if phase.startswith('edit'):
            n=int(phase[4:])
            if mode=='prior' and n not in (8,10):assert s['edited']==0
            else:assert s['edited']>0
        if phase.startswith('summary'):
            if mode=='prior' and phase!='summary0':assert s['edited']==0
            else:assert s['edited']>0
    assert all(abs(s['y'])<=1 for s in seq[len(pre)-1:len(pre)+2]+seq[-2:])
    wheel=[s for s in seq if s['phase'].startswith('wheel')]
    if name=='edit':
        travel=[s['y'] for s in wheel[:2]]
        assert 48<travel[0]<travel[1]<3072
        travel=travel+[0]+travel+[3072,0,3072,0]
    assert len(wheel)==len(travel)
    last=0
    for point,y in zip(wheel,travel):
        assert abs(point['y']-y)<=1 and abs(point['clipY']-point['y']-seq[len(pre)+1]['clipY'])<=1
        if abs(y-last)<=48:assert point['late']==0
        last=y
    if mode=='prior' and name!='voice':
        assert min(s['active']-s['positions'] for s in seq)<0
    return x
