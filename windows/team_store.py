"""Persist only a refresh token and its bound project in Windows Credential Manager."""
import json
import sys
if sys.platform == 'win32':
    import win32cred
    import pywintypes

TARGET = 'io.github.mswcr777.quota/team-v2/'


def load(scope):
    try:
        item = win32cred.CredRead(TARGET + scope, win32cred.CRED_TYPE_GENERIC, 0)
    except pywintypes.error as exc:
        if exc.winerror == 1168:
            return None
        raise
    blob = item['CredentialBlob']
    return json.loads(blob.decode('utf-16-le') if isinstance(blob, bytes) else blob)


def save(team):
    data = dict(project=team.project, key=team.key, refresh=team.refresh, account=team.account)
    win32cred.CredWrite(dict(Type=win32cred.CRED_TYPE_GENERIC, TargetName=TARGET + team.account,
        UserName='Quota', Persist=win32cred.CRED_PERSIST_LOCAL_MACHINE,
        CredentialBlob=json.dumps(data)), 0)


def forget(scope):
    try:
        win32cred.CredDelete(TARGET + scope, win32cred.CRED_TYPE_GENERIC, 0)
    except pywintypes.error as exc:
        if exc.winerror != 1168:
            raise
