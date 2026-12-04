"""Virtual endpoint fixture over production signed Go/DTLS sessions; no OS pad required."""
import argparse
from pathlib import Path

import m3
from account_tools import wait_until
from parallel_sessions import local_nodes


def run(control, host_binary):
    with local_nodes(control, host_binary, {"RD_AVINPUT_FIXTURE": "1"}, registration_mode="open") as (device, _):
        host, hi = device("host")
        viewer, vi = device("viewer")

        def connect(input_grant=True):
            scopes = ["view", "input"] if input_grant else ["view"]
            sid = viewer.rpc("connect", {"peer_id": hi, "scopes": scopes})["sid"]
            ask = host.event("session.invited", lambda p: p["sid"] == sid)
            if ask["approval_policy"] == "ask":
                host.rpc("approve", {"sid":sid, "peer_id":vi, "scopes":scopes})
            m3.secure(host, viewer, sid)
            return {"sid":sid, "generation":1}

        def disconnected(session):
            viewer.rpc("disconnect", session)
            for node in [host,viewer]:
                node.event("session.closed",lambda p:p["sid"]==session["sid"])

        def until(node, predicate, message):
            wait_until(lambda: predicate(node.rpc("gamepad.status", session)), message)

        def mapped(node, flags):
            until(node, lambda s:s.get("mapped")==flags, f"missing driver feedback: {flags}")

        session = connect()
        two = [True,True,False,False]
        zero = [False]*4
        mapped(viewer, two)
        until(host,lambda s:len(s["devices"])==2,"missing initial controller labels")
        initial = host.rpc("gamepad.status", session)
        assert initial["auto_attach"] and initial["backend"]=="test_fixture" and initial["sink_available"]
        assert {d["family"] for d in initial["devices"]} == {"xbox", "playstation"}
        viewer.rpc("gamepad.test.devices",dict(session,names=[]))
        mapped(viewer,zero)
        names=["Xbox Wireless Controller","DualSense Wireless Controller","Nintendo Switch Pro Controller","USB arcade pad"]
        viewer.rpc("gamepad.test.devices",dict(session,names=names))
        mapped(viewer, [True]*4)
        until(host,lambda s: [d["name"] for d in s["devices"]]==names,"missing remote product names")
        assert [d["family"] for d in host.rpc("gamepad.status",session)["devices"]]==["xbox","playstation","switch","generic"]
        host.rpc("gamepad.test.rumble",dict(session,slot=2))
        until(viewer,lambda s:s.get("fixture_rumble")==[2,3800,7600,50],"feedback failed")
        viewer.rpc("gamepad.test.devices",dict(session,names=names[1:]))
        mapped(viewer,[False,True,True,True])
        assert [d["slot"] for d in host.rpc("gamepad.status",session)["devices"]]==[1,2,3]
        host.rpc("session.permissions.set",dict(session,input=False))
        host.rpc("session.permissions.set",dict(session,input=True))
        for node in [host,viewer]:
            until(node,lambda s:not s["enabled"] and not s["active"] and not any(s["connected"]),
                  "input revoke left controller enabled")
        disconnected(session)
        host.rpc("incoming.set",{"gamepad_auto":False})
        session=connect()
        until(viewer,lambda s:s["sink_available"] is True and not s["peer_enabled"],"host preference lost")
        assert host.rpc("gamepad.devices", dict(session, resume_auto=True))["available"]
        assert host.rpc("gamepad.status",session)["enabled"] is False
        disconnected(session)
        sid=viewer.rpc("connect",{"peer_id":hi,"capability":"files"})["sid"]
        host.event("session.invited",lambda p:p["sid"]==sid)
        m3.secure(host,viewer,sid)
        for node in [host,viewer]:
            assert node.rpc("gamepad.status",{"sid":sid,"generation":1},error=True)["data"]["code"]=="FORBIDDEN"
        viewer.rpc("disconnect", {"sid":sid,"generation":1})
        for node in [host,viewer]:
            node.event("session.closed",lambda p:p["sid"]==sid)
        helper, other_id = device("other-account", "helper@example.test")
        scopes=["view","input"]
        host.rpc("incoming.set",{"gamepad_auto":True})
        code=host.rpc("assist.create",{"scopes":scopes})
        redeemed=helper.rpc("assist.redeem",{"code":code["code"]})
        sid=helper.rpc("connect",{"peer_id":hi,"grant_id":redeemed["grant"]["grant_id"],"scopes":scopes})["sid"]
        invite=host.event("session.invited",lambda p:p["sid"]==sid)
        assert not invite["same_account"] and invite["approval_policy"]=="ask"
        host.rpc("approve",{"sid":sid,"peer_id":other_id,"scopes":scopes})
        m3.secure(host,helper,sid)
        target={"sid":sid,"generation":1}
        assert host.rpc("gamepad.devices", dict(target, resume_auto=True))["available"]
        for node in [host,helper]:
            old=node.rpc("gamepad.status",target)
            assert not old["auto_attach"] and not old["enabled"] and not old["active"]
        helper.rpc("gamepad.set",dict(target,enabled=True,slots=[0]))
        wait_until(lambda:host.rpc("gamepad.status",target)["peer_enabled"],"missing manual consent")
        assert not host.rpc("gamepad.status",target)["active"]
        host.rpc("gamepad.set",dict(target,enabled=True,slots=[0]))
        wait_until(lambda:host.rpc("gamepad.status",target)["connected"][0],"both-end manual consent failed")
        print("Test endpoints: auto attach 2, unplug all, four named families, stable slots, rumble,"
              " consent revocation, host preference, files-only isolation and explicit cross-account consent passed.")


def probe(control, host_binary):
    # Prevent creation of any virtual controller. Inspect only backend capability
    # and the physical inventory in the same two RPCs as the shipped UI.
    with local_nodes(control,host_binary) as (device,_):
        host, hi = device("host")
        viewer, _ = device("viewer")
        host.rpc("incoming.set",{"gamepad_auto":False})
        sid=viewer.rpc("connect",{"peer_id":hi,"scopes":["view","input"]})["sid"]
        host.event("session.invited",lambda v:v["sid"]==sid)
        m3.secure(host,viewer,sid)
        target={"sid":sid,"generation":1}
        local=viewer.rpc("gamepad.devices",target)
        remote=host.rpc("gamepad.devices",target)
        assert local["backend"]!="test_fixture" and remote["backend"]!="test_fixture"
        assert not host.rpc("gamepad.status",target)["enabled"]
        print(f"Native physical controllers={len(local['devices'])}; usable={sum(item['usable'] for item in local['devices'])}; "
              f"host backend={remote['backend']}; available={remote['available']}; no virtual pads activated.")


if __name__ == "__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control",type=Path)
    parser.add_argument("host",type=Path)
    parser.add_argument("--native-probe",action="store_true",help="Read native inventory and installed Host capability; no mapping.")
    args=parser.parse_args()
    (probe if args.native_probe else run)(args.control.resolve(),args.host.resolve())
