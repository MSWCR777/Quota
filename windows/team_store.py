"""Persist only a refresh token and its bound project in Windows Credential Manager."""
import json
import sys
if sys.platform == 'win32':
    import win32cred
    import pywintypes

TARGET = 'io.github.mswcr777.quota/team-v1'


def load():
    try:
        item = win32cred.CredRead(TARGET, win32cred.CRED_TYPE_GENERIC, 0)
    except pywintypes.error as exc:
        if exc.winerror == 1168:
            return None
        raise
    return json.loads(item['CredentialBlob'].decode('utf-8'))


def save(team):
    data = dict(project=team.project, key=team.key, refresh=team.refresh, account=team.account)
    win32cred.CredWrite(dict(Type=win32cred.CRED_TYPE_GENERIC, TargetName=TARGET,
        UserName='Quota', Persist=win32cred.CRED_PERSIST_LOCAL_MACHINE,
        CredentialBlob=json.dumps(data).encode('utf-8')), 0)


def forget():
    try:
        win32cred.CredDelete(TARGET, win32cred.CRED_TYPE_GENERIC, 0)
    except pywintypes.error as exc:
        if exc.winerror != 1168:
            raise
