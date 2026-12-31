from datetime import datetime, timezone, timedelta
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from team import Team


class TeamTests(unittest.TestCase):
    def test_preset(self):
        import hashlib
        from team import preset
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp)/'QuotaTeam.json'
            self.assertIsNone(preset(f))
            pair = ('a'*20,'sb_publishable_test')
            f.write_text(json.dumps(dict(project=pair[0],key=pair[1])))
            self.assertIsNone(preset(f))
            with patch('team.TEAM_DIGEST', hashlib.sha256('|'.join(pair).encode()).hexdigest()):
                self.assertEqual(preset(f),pair)

    def test_reject_untrusted_host_and_secret(self):
        for project, key in [('https://evil.invalid','sb_publishable_test'), ('a'*20,'sb_secret_test')]:
            with self.assertRaises(ValueError):
                Team(project, key)

    def test_local_aggregation(self):
        team = Team('a'*20, 'sb_publishable_test')
        now = datetime.now(timezone.utc)
        team.started = now.timestamp() - 30  # independent of filesystem clock resolution
        end = int(now.timestamp())+86400
        def record(when):
            return json.dumps(dict(type='event_msg',timestamp=when.isoformat(),
                payload=dict(type='token_count',info=dict(last_token_usage=dict(total_tokens=41)))))
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root/'2026/12/31/a.jsonl'
            path.parent.mkdir(parents=True)
            path.write_text(record(now-timedelta(hours=2))+'\n'+record(now)+'\n'+record(now))
            team.scan(root,end)
            team.scan(root,end)
            self.assertEqual(sum(team.days.values()),41)
            with path.open('a') as f:
                f.write('\n')
            team.scan(root,end)
            self.assertEqual(sum(team.days.values()),82)
            team.scan(root,end+604800)
            self.assertEqual(sum(team.days.values()),0)

    def test_upload_allowlist(self):
        team = Team('a'*20, 'sb_publishable_test')
        with patch.object(team,'post',return_value={'remaining':100}) as post, patch.object(team,'auth'), tempfile.TemporaryDirectory() as tmp, patch.dict('os.environ',CODEX_HOME=tmp):
            team.sync({'reset':datetime.now().timestamp()+86400,'remaining':88},('user','pass'))
            for call in post.call_args_list:
                self.assertEqual(set(call.args[1]), {'p_tokens','p_client','p_day','p_deadline','p_used'})


class ScopeTests(unittest.TestCase):
    def test_scopes(self):
        from core import account_scope
        a = account_scope('workspace','one@example.test')
        self.assertNotEqual(a, account_scope('workspace','two@example.test'))
        self.assertNotEqual(a, account_scope('other','one@example.test'))
        self.assertEqual(a, account_scope('workspace',' ONE@example.test '))
        self.assertIsNone(account_scope(None,'a'))
        self.assertIsNone(account_scope('id',''))

    def test_changed_identity_rejected(self):
        from core import read_scoped_snapshot, credential_stamp
        from unittest.mock import Mock
        client = Mock(stamp=credential_stamp())
        client.request.side_effect = [
            {'account':{'type':'chatgpt','email':'one@example.test'}},
            {'accountId':'org','rateLimits':{'secondary':{'usedPercent':2,'windowDurationMins':10080,'resetsAt':1900000000}}},
            {'account':{'type':'chatgpt','email':'two@example.test'}}]
        with self.assertRaises(RuntimeError):
            read_scoped_snapshot(client)

    def test_old_session_cannot_upload(self):
        team = Team('a'*20,'sb_publishable_test')
        team.stamp = 'old'
        with patch('team.credential_stamp',return_value='new'), patch('urllib.request.build_opener') as network:
            with self.assertRaises(InterruptedError):
                team.post('/rest/v1/rpc/quota_sync',{})
            network.assert_not_called()


class ShareTests(unittest.TestCase):
    def test_personal_points(self):
        import time
        from team import display_window, weekly_share
        end = int(time.time())+600
        week = dict(remaining=76, duration=10080, reset=end)
        short = dict(remaining=44, duration=300, reset=end)
        self.assertEqual([weekly_share(v) for v in (100,85,76,0)],['33.33%','28.33%','25.33%','0.00%'])
        self.assertIs(display_window(week,False,end,85),week)
        self.assertIs(display_window(short,True,end,85),short)
        self.assertTrue(display_window(week,True,end,None)['pending'])
        self.assertTrue(display_window(week,True,end-1,85)['pending'])
        self.assertEqual(display_window(week,True,end,85)['remaining'],85)
