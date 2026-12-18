import json
import tempfile
import unittest
from pathlib import Path
from relay import Relay, digest, envelope

class RelayTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=".")
        self.addCleanup(self.tmp.cleanup)
        self.sent = []
        self.r = Relay(str(Path(self.tmp.name)/"test.db"), digest("connector"),
                       [digest("first"),digest("second")],lambda *args:self.sent.append(args))
        self.ios = dict(binding=digest("machine"),token="a"*64,os="ios",kinds=["approval","complete"],since=1)
        self.android = dict(self.ios,os="android",token="b"*128,binding=digest("second"),kinds=["approval","failed"])

    def sync(self, key="first", data=None):
        return self.r.dispatch("/sync",key,data or self.ios)

    def post(self, kind="approval"):
        return self.r.dispatch("/notify","connector",dict(kind=kind,body="never forward",
            title="private",hermes=dict(session_id="session/42",profile="sensitive",preview="secret")))

    def test_separate_credentials(self):
        self.assertEqual(self.sync("connector")[0],401)
        self.assertEqual(self.r.dispatch("/notify","first",{})[0],401)
        self.assertEqual(self.sync("random")[0],401)
        self.assertEqual(self.sync(data=dict(self.ios,token="bad"))[0],400)
        self.assertEqual(self.sync(data=dict(self.ios,os="bad"))[0],400)

    def test_device_prefs_and_sanitized_deep_links(self):
        self.sync()
        self.sync("second",self.android)
        self.assertEqual(self.post()[1]["sent"],2)
        for platform,token,event in self.sent:
            self.assertEqual(event["thread"],digest("session/42"))
            self.assertEqual(set(event),{"event","kind","ts","binding","thread"})
            encoded = json.dumps(envelope(platform,token,event))
            for private in ("never forward","sensitive","session/42","private","secret"):
                self.assertNotIn(private,encoded)
        self.assertEqual(self.post("reply")[1]["sent"],1)
        self.assertEqual(self.sent[-1][0],"ios")
        self.assertEqual(self.post("turn_error")[1]["sent"],1)
        self.assertEqual(self.sent[-1][0],"android")
        self.assertEqual([e["kind"] for e in self.sync()[1]["events"]],["approval","complete"])

    def test_mute_and_history(self):
        data = dict(self.ios,muted=[digest("session/42")])
        self.sync(data=data)
        self.assertEqual(self.post()[1]["status"],"filtered")
        self.assertEqual(self.sync(data=data)[1]["events"],[])

    def test_token_rotation_and_retirement(self):
        self.sync()
        self.sync(data=dict(self.ios,token="c"*64))
        self.post()
        self.assertEqual([e[1] for e in self.sent],["c"*64])
        self.r.dispatch("/remove","first",self.android)
        self.assertEqual(self.post()[1]["sent"],1)
        self.r.dispatch("/remove","first",self.ios)
        self.assertEqual(self.post()[1]["sent"],0)

    def test_history_limit(self):
        self.sync()
        for _ in range(102): self.post()
        self.assertEqual(len(self.sync()[1]["events"]),100)
        self.assertEqual(self.sync(data=dict(self.ios,since=9999999999))[1]["events"],[])

    def test_http_contract(self):
        import os
        from unittest.mock import patch
        from starlette.testclient import TestClient
        from relay import create_app
        with patch.dict(os.environ, {"INSTALL_SHA256":digest("install"), "DEVICE_SHA256":digest("device"),
                                    "RELAY_DB":self.tmp.name+"/test-http.sqlite"}):
            with TestClient(create_app()) as client:
                self.assertEqual(client.post("/notify",json={}).status_code,401)
                auth = {"Authorization":"Bearer install"}
                self.assertEqual(client.post("/notify",headers=auth,content=b"bad").status_code,400)
                self.assertEqual(client.post("/notify",headers=auth,content=b"x"*140000).status_code,413)
                res = client.post("/notify",headers=auth,json={"kind":"clarify","hermes":{"session_id":"trial"}})
                self.assertEqual(res.json()["status"],"filtered")
                body = dict(self.ios,kinds=["question"])
                res = client.post("/sync",headers={"Authorization":"Bearer device"},json=body)
                self.assertEqual(res.json()["events"][0]["thread"],digest("trial"))

    def test_provider_failure(self):
        self.sync()
        self.r.send = lambda *_: 1/0
        self.assertEqual(self.post()[1]["status"],"failed")

    def test_payloads(self):
        self.sync()
        self.post()
        e = self.sent[0][2]
        aps = envelope("ios","x",e)["aps"]
        self.assertEqual(aps["category"],"REVIEW")
        self.assertEqual(aps["content-available"],1)
        android = envelope("android","x",e)["message"]
        self.assertNotIn("notification",android)
        self.assertTrue(all(isinstance(v,str) for v in android["data"].values()))

if __name__ == "__main__":
    unittest.main()
