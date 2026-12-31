"""Offline rendering check. Never opens Codex or consumes credits."""
import os
os.environ.setdefault('QT_QPA_PLATFORM','offscreen')
from PySide6.QtWidgets import QApplication
from unittest.mock import patch
from main import Island, ModeSwitch, is_host_process

app=QApplication([])
app.setApplicationName('Quota-test')
island=Island(demo=True)
app.processEvents()
assert not island.grab().isNull()
assert island.width()==240
assert not island.animation.isActive()
island.set_motion(True)
assert island.animation.isActive()
assert is_host_process('ChatGPT.exe')
assert is_host_process('Codex Desktop.exe')
assert not is_host_process('codex.exe', command_line=['codex.exe', 'app-server'])
assert not is_host_process('Quota.exe', r'C:\\Users\\me\\Documents\\Codex\\Quota.exe')
with patch('main.time.time', return_value=100):
    frame_a = island.grab().toImage()
with patch('main.time.time', return_value=104):
    frame_b = island.grab().toImage()
assert frame_a != frame_b, 'animated compact background did not change'
island.expanded=True
island.setFixedSize(350,350)
app.processEvents()
assert not island.grab().isNull()
with patch('main.time.time', return_value=100):
    expanded_a = island.grab().toImage()
with patch('main.time.time', return_value=104):
    expanded_b = island.grab().toImage()
assert expanded_a != expanded_b, 'animated expanded background did not change'
assert island.snapshot['windows'][0]['remaining']==80
assert island.team is None and not island.team_info.isVisible()
from team import Team, weekly_share
assert weekly_share(100,2)=='50.00%' and weekly_share(100)=='33.33%'
assert Team('quota2:'+'a'*20,'sb_publishable_test').url=='https://'+'a'*20+'.supabase.co'
from PySide6.QtWidgets import QProgressBar, QLineEdit, QPushButton
def inspect_login(dialog):
    assert len([f for f in dialog.findChildren(QLineEdit) if not f.isHidden()]) == 2
    next(b for b in dialog.findChildren(QPushButton) if '其他项目' in b.text()).click()
    inputs = dialog.findChildren(QLineEdit)
    assert len([f for f in inputs if not f.isHidden()]) == 3
    inputs[0].setText('a'*20)
    assert len([f for f in inputs if not f.isHidden()]) == 4
    inputs[0].setText('quota2:'+'a'*20+':sb_publishable_test')
    assert inputs[1].isHidden()
    return 0
with patch('main.preset',return_value=('a'*20,'sb_publishable_test')):
    island.modes()
    assert island.page is None and not island.mode_switch.isChecked()
    island.mode_switch.click()
    assert island.page is not None and island.mode_switch.isChecked()
    app.processEvents()
    island.mode_switch.click()
    assert island.page is None and not island.mode_switch.isChecked()
    island.mode_switch.click()
    inspect_login(island.page)
    password = island.page.findChildren(QLineEdit)[-1]
    password.setText('synthetic')
    island.bind_scope('new')
    assert island.page is None and not password.text()
    island.bind_scope(None)
assert island.team is None
island.team = Team("a"*20, "sb_publishable_test")
from tempfile import TemporaryDirectory
from PySide6.QtCore import QSettings
with TemporaryDirectory() as folder:
    prefs = QSettings(folder + '/test.ini', QSettings.IniFormat)
    with patch.object(island, 'settings', prefs):
        def sample(n, reset=1):
            island.check_balance(n, 'member', reset)
        sample(25)
        assert not island.notice
        sample(10)
        assert '10%' in island.notice and island.notice_timer.isActive()
        island.notice_session = None
        sample(35); sample(9)
        assert not island.notice
        sample(0)
        assert island.notice
        sample(80,2)
        assert not island.notice
        sample(30,2)
        assert '30%' in island.notice
        island.notice_timer.stop()
        island.clear_notice()
    prefs.sync()
    del prefs
island.members = [dict(label=f'user{i}@example.com', mine=i==0, tokens=12345,
                       remaining=value, synced=1700000000) for i,value in enumerate((100,25,0))]
island.logout_action.setVisible(True)
island.modes()
app.processEvents()
from PySide6.QtTest import QTest
from PySide6.QtCore import Qt, QPoint
QTest.mouseClick(island, Qt.LeftButton, pos=QPoint(316,28))
assert not island.expanded and island.page is None and island.mode_switch.isHidden()
QTest.mouseClick(island, Qt.LeftButton, pos=QPoint(60,20))
app.processEvents()
assert island.expanded and island.mode_switch.isChecked() and island.page is not None
bars = island.page.findChildren(QProgressBar)
assert [b.value() for b in bars] == [10000,2500,0]
assert all(b.isVisible() and b.width()>200 for b in bars)
assert island.page.minimumSizeHint().height() <= island.page.height()
island.members[2]['synced'] = None
island.modes()
assert len(island.page.findChildren(QProgressBar)) == 2
island.close_modes()
island.logout_action.setVisible(False)
island.team.deadline = int(island.week()["reset"])
assert not island.grab().isNull()
island.result_deadline = island.team.deadline
island.team_result = 85.0
assert not island.grab().isNull()
island.expanded = False
island.setFixedSize(240,40)
assert not island.grab().isNull()
island.end_team()
assert island.team is None and island.week()["remaining"] == 97
island.tray.hide()
island.close()
print('PASS: process recognition plus animated compact and expanded rendering, demo only')

# Verify an isolated, synthetic credential round trip in Windows CI.
import sys
if sys.platform == 'win32':
    import team_store, uuid
    team = Team('a'*20,'sb_publishable_test')
    team.refresh = 'synthetic-session'
    team.account = island.scope = 'testA'
    with patch.object(team_store, 'TARGET', 'Quota/Test/'+str(uuid.uuid4())):
        try:
            team_store.save(team)
            assert team_store.load('testA')['refresh'] == team.refresh
            with patch.object(Team,'sync',return_value={}):
                assert island.restore_team()
                assert island.team_action.isChecked()
                with patch.object(island.settings, 'value', side_effect=lambda name,*args,**kw:name.endswith('/testA')):
                    island.bind_scope('testB')
                    assert island.team is None and not island.restore_pending
                    island.bind_scope('testA')
                    assert island.restore_pending and island.logout_action.isVisible()
                    island.bind_scope(None)
                    assert not island.restore_pending and not island.logout_action.isVisible()
                island.bind_scope('testB')
                assert island.team is None and island.personal_action.isChecked()
                assert not island.logout_action.isVisible() and team_store.load('testB') is None
                island.bind_scope('testA')
                island.select_personal()
                assert not island.team and island.personal_action.isChecked()
                assert island.restore_team()
                assert island.team.refresh == team.refresh
                island.sign_out()
                assert not island.team and team_store.load('testA') is None
        finally:
            team_store.forget('testA')
    print('PASS: credential persistence, resume and logout')
