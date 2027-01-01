"""Nonprivileged tests of cycles, counters, admission and restores."""
import json
from pathlib import Path
import tempfile
import engine as e

class Sim:
    def __init__(self):
        self.gen="startup"
        self.rx=self.tx=self.b=0
    def __call__(self,*args,script=None):
        if args[0]=="wg": return "sample 12"
        if script:
            self.rules=script
            self.gen=script.split("add chain inet zen_limits ")[1].splitlines()[0]
            self.rx=self.tx=self.b=0
            return ""
        rules=[{"chain":{"name":self.gen}}]
        for x,n in (("r",self.rx),("t",self.tx),("b",self.b)):
            rules.append({"rule":{"comment":x+"1","expr":[{"counter":{"bytes":n}}]}})
        return json.dumps({"nftables":rules})

with tempfile.TemporaryDirectory() as tmp:
    e.BASE=Path(tmp)
    (e.BASE/"relay").write_text("1.1.1.1")
    eng=e.Engine()
    sim=Sim()
    users={1:dict(id=1,ip="10.8.0.2",ip6="fd00::2",created="a",key="sample",name="example",enabled=True,expires=None)}
    def do(ts,op="state",**kw):
        return eng.step(dict(op=op,**kw),sim,users,ts)
    def row(ts):
        return do(ts)["users"][0]
    plan=dict(quota=6000,up=0.1,down=2.5,period=1)
    do(10,"policy",id=1,**plan)
    assert 'quota over 6000 bytes' in sim.rules and '12500 bytes/second' in sim.rules
    assert '312500 bytes/second' in sim.rules and 'fd00::2' in sim.rules
    sim.rx,sim.tx=1000,3000
    assert row(13)["used"]==4000
    eng.db.close()
    eng=e.Engine()
    sim.rx=1100
    assert row(14)["used"]==4100
    sim.gen="startup"
    assert row(15)["used"]==4100 and "quota over 1900 bytes" in sim.rules
    sim.b=1024
    assert row(16)["blocked"]
    assert row(17)["blocked"]
    assert not row(86410)["blocked"] and row(86410)["used"]==0
    sim.rx=500
    r=row(86410+4*86400+60)
    assert r["resetAt"]==86410+5*86400 and r["used"]==0
    sim.rx=250
    do(500000,'reset',id=1)
    assert row(500001)["resetAt"]==586400
    sim.rx=6001
    assert row(500002)["blocked"]
    do(500003,"policy",id=1,**dict(plan,quota=9000))
    assert not row(500004)["blocked"] and "quota over 2999 bytes" in sim.rules
    do(500005,"defaults",**plan)
    users[1]["created"]="b"
    assert row(500006)["used"]==0 and row(500006)["quota"]==6000
    users.clear()
    assert do(500007)["users"]==[]
    for key,val in (("down",-1),("up",0.0001),("quota",9.1),("quota",False),("period",366)):
        try: e.validate(dict(plan,**{key:val}))
        except e.Invalid: pass
        else: raise AssertionError(key)
    eng.db.close()
print("Usage snapshots, reboots, expiry cycles, policy changes, deletion and bounds passed.")
