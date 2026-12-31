"""Optional Supabase client. No network or session reads until explicit sign-in."""
from datetime import datetime, timezone
import json
import hashlib
from core import credential_stamp
import sys
import os
from pathlib import Path
import re
import time
import urllib.request
import uuid


TEAM_DIGEST = "bd9d04eb8e337748b8b6a7cf7b02b858e910c9e67472e4c1e147cb8dba776844"


def preset(path=None):
    if path is None:
        base = sys.executable if getattr(sys, 'frozen', False) else __file__
        path = Path(base).parent / 'QuotaTeam.json'
    try:
        data = json.loads(path.read_text(encoding='utf-8'))
        project, key = data['project'], data['key']
        if hashlib.sha256((project + '|' + key).encode()).hexdigest() == TEAM_DIGEST:
            return project, key
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class TeamSyncError(Exception):
    pass


class Team:
    def __init__(self, project, key):
        self.v2 = project.startswith('quota2:')
        host = project.removeprefix('quota2:')
        if not re.fullmatch('[a-z0-9]{20}', host) or not re.fullmatch('sb_publishable_[A-Za-z0-9_-]+', key):
            raise ValueError('请输入项目 ID 和公开密钥')
        self.url = 'https://' + host + '.supabase.co'
        self.project = project
        self.account = None
        self.stamp = None
        self.save_refresh = None
        self.key = key
        self.client = str(uuid.uuid4())
        self.deadline = None
        self.started = time.time()
        self.offsets = {}
        self.days = {}
        self.access = self.refresh = ''
        self.expires = 0
        self.cancelled = False

    def post(self, path, data):
        if self.cancelled or (self.stamp is not None and credential_stamp() != self.stamp):
            raise InterruptedError()
        headers = {'Content-Type': 'application/json', 'apikey': self.key}
        if path.startswith('/rest/'):
            headers['Authorization'] = 'Bearer ' + self.access
        req = urllib.request.Request(self.url + path, json.dumps(data).encode(), headers)
        try:
            with urllib.request.build_opener(NoRedirect).open(req, timeout=12) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            if self.v2 and path.startswith('/rest/'):
                reason = json.load(error).get('message')
                message = {'Change initial password':'请在「管理与改密」中设置自己的密码',
                           'Pool unavailable':'请管理员为当前 GPT 账号分配额度池',
                           'Not a team member':'成员不存在或已停用',
                           'Weekly reset mismatch':'请核对 GPT 账号及周重置时间'}.get(reason)
                if message:
                    raise TeamSyncError(message) from None
            raise

    def auth(self, email=None, password=None):
        grant = 'password' if email else 'refresh_token'
        body = dict(email=email, password=password) if email else dict(refresh_token=self.refresh)
        result = self.post('/auth/v1/token?grant_type=' + grant, body)
        self.access, self.refresh = result['access_token'], result['refresh_token']
        self.expires = time.time() + result['expires_in'] - 90

    def scan(self, root, deadline):
        if self.deadline != deadline:
            self.days.clear()
            self.deadline = deadline
        today = datetime.now(timezone.utc).date().isoformat()
        self.days.setdefault(today, 0)
        for path in root.glob('*/*/*/*.jsonl'):
            if self.cancelled:
                raise InterruptedError()
            if path.is_symlink() or not path.is_file():
                continue
            stat = path.stat()
            offset = self.offsets.get(path, 0)
            if stat.st_mtime < self.started - 2 or stat.st_size <= offset:
                continue
            with path.open('rb') as file:
                file.seek(offset)
                for line in file:
                    if self.cancelled:
                        raise InterruptedError()
                    if not line.endswith(b'\n'):
                        break
                    self.offsets[path] = file.tell()
                    if b'token_count' not in line:
                        continue
                    try:
                        event = json.loads(line)
                        p = event['payload']
                        if event['type'] != 'event_msg' or p['type'] != 'token_count':
                            continue
                        stamp = datetime.fromisoformat(event['timestamp'].replace('Z','+00:00'))
                        if not max(self.started, deadline-604800) <= stamp.timestamp() < deadline:
                            continue
                        count = int(p['info']['last_token_usage']['total_tokens'])
                        day = stamp.astimezone(timezone.utc).date().isoformat()
                        self.days[day] = self.days.get(day, 0) + max(0, count)
                    except (ValueError, KeyError, TypeError):
                        continue

    def sync(self, week, login=None):
        if login:
            self.auth(*login)
        elif self.expires <= time.time():
            self.auth()
            if self.save_refresh:
                self.save_refresh(self)
        deadline = int(week['reset'])
        def report(day, n):
            payload = dict(p_deadline=deadline,
                p_used=100-week['remaining'], p_client=self.client, p_day=day, p_tokens=n)
            if self.v2:
                payload['p_scope'] = self.account
            return self.post('/rest/v1/rpc/quota_sync' + ('_v2' if self.v2 else ''), payload)
        if login:
            report(datetime.now(timezone.utc).date().isoformat(), 0)
            if self.save_refresh:
                self.save_refresh(self)
            self.started = time.time()
        self.scan(Path(os.getenv('CODEX_HOME', Path.home()/'.codex'))/'sessions', deadline)
        for day, n in self.days.items():
            result = report(day, n)
        return result


def weekly_share(balance, size=3):
    """Convert a personal 0–100 balance to points of the full weekly pool."""
    return f'{max(0, min(100, balance))/(2 if size == 2 else 3):.2f}%'


def display_window(window, team_active, deadline, balance):
    if not team_active or window['duration'] != 10080:
        return window
    pending = balance is None or int(window['reset']) != deadline or window['reset'] <= time.time()
    return dict(window, remaining=0 if pending else balance, estimate=True, pending=pending)
