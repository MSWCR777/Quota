"""Quota Windows desktop edition. Run --demo for a credential-free preview."""
import hashlib
import webbrowser
import tempfile
import re
import math
import ntpath
import os
from pathlib import Path
import queue
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from functools import lru_cache
import time
import ctypes
import psutil
from PySide6.QtCore import Qt, QVariantAnimation, QSettings, QTimer, QRectF, QPoint, QPointF, QStandardPaths
from PySide6.QtGui import QColor, QPainter, QPainterPath, QLinearGradient, QFont, QFontDatabase, QIcon, QPixmap
from PySide6.QtNetwork import QLocalServer, QLocalSocket
from PySide6.QtWidgets import (QApplication, QWidget, QSystemTrayIcon, QMenu, QDialog,
    QLineEdit, QVBoxLayout, QHBoxLayout, QLabel, QPushButton, QScrollArea, QFrame, QButtonGroup, QProgressBar, QCheckBox)
from team import Team, TeamSyncError, preset, weekly_share, display_window
import team_store
from core import read_scoped_snapshot, Session, PendingKeys, credential_stamp, discover_codex, parse_snapshot


def windows_session_id():
    """Separate an automation/sandbox instance from the interactive desktop."""
    if os.name != 'nt':
        return 'portable'
    session_id = ctypes.c_ulong()
    if ctypes.windll.kernel32.ProcessIdToSessionId(os.getpid(), ctypes.byref(session_id)):
        return str(session_id.value)
    return os.environ.get('SESSIONNAME', 'desktop').replace('\\', '_')


INSTANCE_NAME = 'io.github.mswcr777.quota.' + windows_session_id()


@lru_cache(maxsize=1)
def ui_family():
    """Keep Latin and CJK metrics consistent instead of falling back to SimSun."""
    available = set(QFontDatabase.families())
    for family in ('Microsoft YaHei UI', 'Segoe UI Variable Text', 'Segoe UI'):
        if family in available:
            return family
    return QApplication.font().family()


@lru_cache(maxsize=64)
def ui_font(size, weight=QFont.Weight.Normal):
    font = QFont(ui_family(), size, weight)
    font.setStyleStrategy(QFont.StyleStrategy.PreferAntialias)
    return font


def notify_existing_instance():
    socket = QLocalSocket()
    socket.connectToServer(INSTANCE_NAME)
    if not socket.waitForConnected(500):
        return False
    socket.write(b'show')
    socket.flush()
    socket.waitForBytesWritten(500)
    socket.disconnectFromServer()
    return True


def is_host_process(name, executable='', command_line=None):
    """Recognize old and new ChatGPT/Codex desktop process layouts."""
    name = (name or '').lower()
    executable = (executable or '').lower()
    command = ' '.join(command_line or []).lower()
    if 'app-server' in command or 'exec-server' in command:
        return False
    identity = ' '.join((name, ntpath.basename(executable).lower()))
    return any(token in identity for token in ('chatgpt', 'codex'))


class Worker(threading.Thread):
    def __init__(self, events, keys):
        super().__init__(daemon=True)
        self.events, self.keys = events, keys
        self.commands = queue.Queue()
        self.done = threading.Event()
        self.session = None
        self.generation = 0

    def run(self):
        while not self.done.is_set():
            try:
                generation, action, snapshot = self.commands.get(timeout=.5)
            except queue.Empty:
                continue
            try:
                if generation != self.generation:
                    continue
                if action == 'stop':
                    if self.session:
                        self.session.close()
                    self.session = None
                    continue
                if self.session and self.session.stamp != credential_stamp():
                    self.session.close()
                    self.session = None
                if not self.session:
                    self.session = Session([discover_codex(), 'app-server'])
                    self.session.on_account_change = lambda g=generation: self.events.put((g,'identity',None))
                if action == 'reset':
                    if not snapshot or snapshot['stamp'] != self.session.stamp or not snapshot.get('account'):
                        raise RuntimeError('账号已变化，请重新确认')
                    current = parse_snapshot(self.session.request('account/rateLimits/read'))
                    if current['account'] != snapshot['account']:
                        raise RuntimeError('账号已变化，请重新确认')
                    credit_id = snapshot.get('selected_credit')
                    if not credit_id or credit_id not in [item['id'] for item in current.get('credit_items', [])]:
                        raise RuntimeError('所选重置卡已变化，请重新选择')
                    key = self.keys.key(snapshot['account'], credit_id)
                    result = self.session.request('account/rateLimitResetCredit/consume',
                        {'idempotencyKey': key, 'creditId': credit_id}, timeout=25)
                    outcome = result.get('outcome', 'uncertain')
                    if outcome in ('reset', 'alreadyRedeemed', 'noCredit', 'nothingToReset'):
                        self.keys.resolve(snapshot['account'], credit_id)
                    self.events.put((generation, 'message', {'reset': '重置成功', 'alreadyRedeemed': '此请求已完成',
                        'noCredit': '没有可用重置卡', 'nothingToReset': '当前无需重置'}.get(outcome, '结果未确认，重试会复用原请求')))
                data = read_scoped_snapshot(self.session)
                self.events.put((generation, 'snapshot', data))
            except Exception as error:
                self.events.put((generation, 'error', str(error)))
                if self.session:
                    self.session.close()
                self.session = None
        if self.session:
            self.session.close()


def host_running():
    if os.name != 'nt':
        return any(is_host_process(p.info['name'], p.info['exe'], p.info['cmdline'])
                   for p in psutil.process_iter(['name', 'exe', 'cmdline']))

    # Enumerate visible windows first. Avoid walking every background process.
    checked = set()
    # Match the user's visible desktop state: minimized/hidden ChatGPT should
    # hide Quota, while a restored window should reveal it within the next tick.
    visible = ctypes.c_bool(False)
    user32 = ctypes.windll.user32
    callback_type = ctypes.WINFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)

    def inspect(hwnd, _):
        if not user32.IsWindowVisible(hwnd) or user32.IsIconic(hwnd) or not user32.GetWindowTextLengthW(hwnd):
            return True
        pid = ctypes.c_ulong()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if not pid.value or pid.value in checked:
            return True
        checked.add(pid.value)
        try:
            process = psutil.Process(pid.value)
            name = process.name()
            if is_host_process(name) and is_host_process(name, command_line=process.cmdline()):
                visible.value = True
                return False
        except psutil.Error:
            pass
        return True

    user32.EnumWindows(callback_type(inspect), 0)
    return visible.value


class ResetCreditDialog(QDialog):
    def __init__(self, items, parent=None):
        super().__init__(parent, Qt.WindowType.FramelessWindowHint | Qt.WindowType.Dialog)
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground)
        self.setModal(True)
        self.setFixedSize(360, 390)
        self.selected = None

        card = QFrame(self)
        card.setObjectName('card')
        card.setGeometry(0, 0, 360, 390)
        layout = QVBoxLayout(card)
        layout.setContentsMargins(22, 20, 22, 20)
        layout.setSpacing(12)
        title = QLabel('选择重置卡')
        title.setObjectName('title')
        subtitle = QLabel('将同时恢复 5 小时和 7 天额度')
        subtitle.setObjectName('muted')
        layout.addWidget(title)
        layout.addWidget(subtitle)

        scroll = QScrollArea()
        scroll.setWidgetResizable(True)
        scroll.setFrameShape(QFrame.Shape.NoFrame)
        body = QWidget()
        choices = QVBoxLayout(body)
        choices.setContentsMargins(0, 4, 0, 4)
        choices.setSpacing(8)
        group = QButtonGroup(self)
        group.setExclusive(True)
        now = time.time()
        for index, item in enumerate(items):
            expiry = item.get('expires')
            validity = ('长期有效' if expiry is None else
                        '有效期至 ' + time.strftime('%Y-%m-%d %H:%M', time.localtime(expiry)))
            badge = ('长期有效' if expiry is None else
                     (f'{max(0, int((expiry-now)/86400))} 天后到期'))
            button = QPushButton(f'  第 {index+1} 张 · 全量重置\n  {validity}     {badge}')
            button.setCheckable(True)
            button.setProperty('credit_id', item['id'])
            button.setMinimumHeight(58)
            group.addButton(button)
            choices.addWidget(button)
            if index == 0:
                button.setChecked(True)
                self.selected = item['id']
        group.buttonClicked.connect(lambda button: setattr(self, 'selected', button.property('credit_id')))
        choices.addStretch()
        scroll.setWidget(body)
        layout.addWidget(scroll, 1)

        actions = QHBoxLayout()
        cancel = QPushButton('取消')
        confirm = QPushButton('确认使用所选卡')
        cancel.setObjectName('secondary')
        confirm.setObjectName('primary')
        cancel.clicked.connect(self.reject)
        confirm.clicked.connect(self.accept)
        confirm.setEnabled(bool(items))
        actions.addWidget(cancel)
        actions.addWidget(confirm)
        layout.addLayout(actions)
        self.setStyleSheet('''
            #card { background: qlineargradient(x1:0,y1:0,x2:1,y2:1, stop:0 #10231a, stop:1 #080c0a);
                    border: 1px solid rgba(150,220,180,75); border-radius: 24px; }
            QLabel { color: #f7faf8; font-family: "Microsoft YaHei UI"; }
            #title { font-size: 21px; font-weight: 600; }
            #muted { color: rgba(255,255,255,120); font-size: 11px; }
            QScrollArea, QScrollArea > QWidget > QWidget { background: transparent; }
            QPushButton { color: rgba(255,255,255,180); text-align: left; padding: 7px 12px;
                          border: 1px solid rgba(255,255,255,20); border-radius: 14px;
                          background: rgba(255,255,255,9); font-family: "Microsoft YaHei UI"; }
            QPushButton:hover { background: rgba(255,255,255,18); }
            QPushButton:checked { color: #eafff1; border-color: rgba(130,235,175,100); background: #193a28; }
            #primary, #secondary { min-height: 36px; text-align: center; font-weight: 600; }
            #primary { color: #07100c; background: #8de1ad; border: none; }
            #primary:hover { background: #a0edbd; }
            #secondary { background: rgba(255,255,255,15); }
        ''')


class PixelDrag:
    """Keep the original HWND offset in device pixels on the starting monitor."""
    def __init__(self, widget):
        from ctypes import wintypes as w

        class MonitorInfo(ctypes.Structure):
            _fields_ = [('size', w.DWORD), ('monitor', w.RECT),
                        ('work', w.RECT), ('flags', w.DWORD)]

        self.hwnd = w.HWND(int(widget.winId()))
        self.screen = widget.screen()
        self.scale = widget.devicePixelRatioF()
        self.user = ctypes.WinDLL('user32')
        monitor_for = self.user.MonitorFromWindow
        monitor_for.restype = w.HANDLE
        monitor = w.HANDLE(monitor_for(self.hwnd, 2))
        info = MonitorInfo(ctypes.sizeof(MonitorInfo))
        rect = w.RECT()
        if not (self.user.GetMonitorInfoW(monitor, ctypes.byref(info))
                and self.user.GetWindowRect(self.hwnd, ctypes.byref(rect))):
            raise OSError("Cannot read monitor geometry")
        self.x, self.y = rect.left, rect.top
        self.last = (self.x, self.y)
        self.left, self.top = info.work.left, info.work.top
        self.right = info.work.right - (rect.right - rect.left)
        self.bottom = info.work.bottom - (rect.bottom - rect.top)

    def move(self, delta):
        x = max(self.left, min(self.right, self.x + round(delta.x()*self.scale)))
        y = max(self.top, min(self.bottom, self.y + round(delta.y()*self.scale)))
        if (x, y) == self.last:
            return True
        # SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE. Leave compositing to Windows.
        if not self.user.SetWindowPos(self.hwnd, None, x, y, 0, 0, 0x0015):
            return False
        self.last = (x, y)
        return True


class ModeSwitch(QCheckBox):
    def __init__(self, active):
        super().__init__()
        self.setAccessibleName('团队模式')
        self.setToolTip('关闭为个人模式，开启为团队模式')
        self.setFixedSize(42, 24)
        self.setCursor(Qt.PointingHandCursor)
        self.setChecked(active)
        self.slide = QVariantAnimation(self)
        self.slide.setDuration(140)
        self.slide.setStartValue(float(not active))
        self.slide.setEndValue(float(active))
        self.slide.valueChanged.connect(lambda _: self.update())

    def hitButton(self, pos):
        return self.rect().contains(pos)

    def paintEvent(self, event):
        painter = QPainter(self)
        painter.setRenderHint(QPainter.Antialiasing)
        painter.setPen(QColor('#baffed') if self.hasFocus() else Qt.NoPen)
        painter.setBrush(QColor('#168564' if self.isChecked() else '#535f5b'))
        painter.drawRoundedRect(QRectF(1,1,40,22),11,11)
        progress = self.slide.currentValue() if self.slide.state() == QVariantAnimation.State.Running else float(self.isChecked())
        painter.setPen(Qt.NoPen)
        painter.setBrush(QColor('white'))
        painter.drawEllipse(QPointF(12+18*progress,12),9,9)
        painter.end()


class Island(QWidget):
    def __init__(self, demo=False):
        super().__init__(None, Qt.WindowType.FramelessWindowHint | Qt.WindowType.WindowStaysOnTopHint | Qt.WindowType.Tool)
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground)
        self.setWindowTitle('Quota')
        self.setAccessibleName('Quota 额度浮窗，点击展开，拖动移动')
        self.demo, self.expanded, self.busy = demo, False, False
        self.force_visible_until = 0
        self.hovered_control = None
        self.setMouseTracking(True)
        self.settings = QSettings('Quota', 'Quota')
        self.motion = False if demo else self.settings.value('motion', False, type=bool)
        self.pool = ThreadPoolExecutor(max_workers=1)
        self.countdown = None
        self.snapshot = None
        self.message = '正在连接…'
        self.pixel_drag = None
        self.drag_origin = None
        self.dragged = False
        self.events = queue.Queue()
        folder = Path(QStandardPaths.writableLocation(QStandardPaths.StandardLocation.AppLocalDataLocation))
        self.worker = Worker(self.events, PendingKeys(folder / 'pending-resets.json'))
        if not demo:
            self.worker.start()
        self.state = None
        self.last_read = 0
        self.setFixedSize(240, 40)
        area = QApplication.primaryScreen().availableGeometry()
        self.place(QPoint(area.center().x()-120, area.top()+12))
        for screen in QApplication.screens():
            self.watch_screen(screen)
        QApplication.instance().screenAdded.connect(self.watch_screen)
        QApplication.instance().screenRemoved.connect(self.reposition)
        self.probes = queue.Queue()
        self.probing = False

        self.timer = QTimer(self)
        self.timer.timeout.connect(self.tick)
        self.timer.start(250)
        self.animation = QTimer(self)
        self.animation.setInterval(65)
        self.animation.timeout.connect(self.update)
        QTimer.singleShot(0, self.tick)
        self.last_sync = 0
        pix = QPixmap(32, 32)
        pix.fill(QColor('#163426'))
        painter = QPainter(pix)
        painter.setPen(Qt.GlobalColor.white)
        painter.setFont(ui_font(20, QFont.Weight.Bold))
        painter.drawText(pix.rect(), Qt.AlignmentFlag.AlignCenter, 'Q')
        painter.end()
        self.tray = QSystemTrayIcon(QIcon(pix), self)
        self.tray.setToolTip('Quota')
        menu = QMenu()
        menu.addAction('刷新额度', self.refresh)
        motion = menu.addAction('动态效果')
        self.pool_size = 3
        self.login_error = ""
        self.page = None
        self.notice_timer = QTimer(self)
        self.notice_timer.setSingleShot(True)
        self.notice_timer.timeout.connect(self.clear_notice)
        self.mode_switch = ModeSwitch(False)
        self.mode_switch.setParent(self)
        self.mode_switch.move(175,16)
        self.mode_switch.hide()
        self.mode_switch.clicked.connect(self.change_mode)
        self.motion_action = motion
        motion.setCheckable(True)
        motion.setChecked(self.motion)
        motion.toggled.connect(self.set_motion)
        self.team_pool = ThreadPoolExecutor(max_workers=1)
        self.session_lock = threading.Lock()
        self.member_dialog = None
        self.restore_pending = False
        self.scope = None
        self.scope_epoch = 0
        menu.addSeparator()
        self.personal_action = menu.addAction('个人模式', self.select_personal)
        self.team_action = menu.addAction('团队模式', self.team_menu)
        for action in (self.personal_action, self.team_action):
            action.setCheckable(True)
            action.setEnabled(not demo)
        self.team_info = menu.addAction('')
        self.team_info.setEnabled(False)
        self.members_action = menu.addAction('查看三人用量', self.show_members)
        self.logout_action = menu.addAction('退出团队账号', self.sign_out)
        self.logout_action.setVisible(False)
        self.end_team()
        self.team_action.setChecked(self.restore_pending)
        self.personal_action.setChecked(not self.restore_pending)
        menu.addSeparator()
        menu.addAction('退出', self.quit)
        self.menu = menu
        self.tray.setContextMenu(menu)
        self.tray.show()
        if demo:
            self.snapshot = {'windows': [{'remaining': 80, 'duration': 300, 'reset': time.time()+16000},
                {'remaining': 97, 'duration': 10080, 'reset': time.time()+580000}], 'credits': 0, 'plan': 'DEMO'}
            self.message = '示例数据'
            self.show()

    def bind_scope(self, scope):
        if self.scope == scope:
            return
        self.end_team()
        self.close_modes()
        self.pool_size = 3
        self.login_error = ""
        self.scope_epoch += 1
        self.scope = scope
        known = bool(scope and self.settings.value('teamRemembered/'+scope,False,type=bool))
        self.restore_pending = bool(known and self.settings.value('teamActive/'+scope,False,type=bool))
        self.logout_action.setVisible(known)
        self.personal_action.setChecked(not self.restore_pending)
        self.team_action.setChecked(self.restore_pending)
        self.modes()

    def change_mode(self, enabled):
        if enabled:
            self.team_menu()
        else:
            self.select_personal()
        self.mode_switch.setChecked(self.page is not None)
        if self.mode_switch.isChecked() == enabled:
            self.mode_switch.slide.start()

    def select_personal(self):
        self.restore_pending = False
        if not self.demo and self.scope:
            self.settings.setValue('teamActive/'+self.scope, False)
        self.end_team()
        self.close_modes()

    def sign_out(self):
        if not self.scope:
            return
        self.select_personal()
        try:
            team_store.forget(self.scope)
        except Exception:
            self.tray.showMessage('退出未完成', '无法清除 Windows 凭据管理器中的团队登录，请重试')
            return
        if not self.demo: self.settings.setValue('teamRemembered/'+self.scope, False)
        self.logout_action.setVisible(False)

        self.refresh_modes()

    def close_modes(self):
        self.mode_switch.setChecked(False)
        if self.page is not None:
            for field in self.page.findChildren(QLineEdit):
                field.clear()
            self.page.hide()
            self.page.deleteLater()
            self.page = None
        self.update()

    def open_console(self):
        base = Path(sys.executable if getattr(sys, 'frozen', False) else __file__).resolve().parent
        path = base / 'QuotaTeam.html'
        if path.is_file() and self.scope and re.fullmatch('[a-f0-9]{64}',self.scope):
            if not hasattr(self,'console_dir'):
                self.console_dir = tempfile.TemporaryDirectory(prefix='Quota-')
            page = Path(self.console_dir.name) / ('QuotaTeam-'+self.scope[:12]+'.html')
            source = path.read_text(encoding='utf-8')
            page.write_text(source.replace('location.hash.slice(1)',repr(self.scope)),encoding='utf-8')
            webbrowser.open(page.as_uri())
        else:
            self.tray.showMessage('团队管理','请先连接 GPT，并确认已安装 QuotaTeam.html')

    def modes(self, login=False):
        self.close_modes()
        self.mode_switch.setVisible(self.expanded)
        if not self.expanded or not (login or self.team or self.restore_pending):
            return
        self.mode_switch.setChecked(True)
        page = self.page = QWidget(self)
        page.setGeometry(20, 60, 310, 274)
        page.setStyleSheet("""
            QLabel {color:#cddbd5;font-size:12px}
            QPushButton,QLineEdit {background:#25332f;color:white;border:1px solid #35453f;
                border-radius:7px;padding:4px;font-size:12px}
            QPushButton:hover,QPushButton:checked {background:#25604c}
            QLineEdit:focus {border-color:#67dcb2}
        """)
        form = QVBoxLayout(page)
        form.setContentsMargins(0,0,0,0)
        form.setSpacing(5)
        row = QHBoxLayout()
        form.addLayout(row)
        heading = QLabel('团队登录' if login else '本周份额')
        heading.setStyleSheet('font-size:16px;font-weight:600;color:#f1faf7')
        row.addWidget(heading)
        row.addStretch()
        manage = QPushButton('管理与改密 ↗')
        manage.clicked.connect(self.open_console)
        row.addWidget(manage)
        motion = QPushButton('动效')
        motion.setCheckable(True)
        motion.setChecked(self.motion)
        motion.clicked.connect(lambda: self.motion_action.toggle())
        row.addWidget(motion)
        if login:
            self.login_form(form, page)
        elif self.team or self.restore_pending:
            status = QLabel(self.notice or self.team_info.text())
            if self.notice:
                status.setStyleSheet("color:#ffb754")
            status.setTextFormat(Qt.PlainText)
            status.setWordWrap(True)
            form.addWidget(status)
            if self.members:
                caption = QLabel(f'{self.pool_size} 人共享    /    每人上限 {weekly_share(100,self.pool_size)}    ·    估算值')
                caption.setStyleSheet('color:#94b8ab;font-size:11px')
                form.addWidget(caption)
            for m in self.members:
                card = QFrame()
                card.setStyleSheet('QFrame#member {border-radius:10px;background:' +
                    ('#194236;border:1px solid #34745e' if m['mine'] else '#182c26') + '}')
                card.setObjectName('member')
                box = QVBoxLayout(card)
                box.setContentsMargins(8,4,8,4)
                box.setSpacing(3)
                top = QHBoxLayout()
                box.addLayout(top)
                label = QLabel(m['label'] + (' · 我' if m['mine'] else ''))
                label.setTextFormat(Qt.PlainText)
                label.setToolTip(m['label'])
                label.setMinimumWidth(0)
                label.setTextInteractionFlags(Qt.TextSelectableByMouse)
                top.addWidget(label,1)
                detail = '本周尚未同步'
                if m['synced'] is not None:
                    balance = min(100, max(0, m['remaining']))
                    color = '#ff7676' if balance <= 10 else '#ffb754' if balance <= 30 else '#72e7be'
                    amount = QLabel(weekly_share(balance,self.pool_size))
                    amount.setStyleSheet(f'color:{color};font-weight:600')
                    top.addWidget(amount)
                    bar = QProgressBar()
                    bar.setRange(0,10000)
                    bar.setValue(round(balance*100))
                    bar.setAccessibleName(m['label'] + ' 个人份额剩余比例')
                    bar.setTextVisible(False)
                    bar.setFixedHeight(5)
                    bar.setStyleSheet('QProgressBar{border:none;border-radius:2px;background:#374c46}'
                                      'QProgressBar::chunk{border-radius:2px;background:'+color+'}')
                    box.addWidget(bar)
                    stamp = time.strftime('%m-%d %H:%M', time.localtime(m['synced']))
                    detail = f"{m['tokens']:,} Tokens    ·    同步 {stamp}"
                info = QLabel(detail)
                info.setStyleSheet('font-size:10px;color:#bbc9c5')
                box.addWidget(info)
                form.addWidget(card)
        form.addStretch()
        if not login and self.logout_action.isVisible():
            logout = QPushButton('退出团队账号')
            logout.clicked.connect(self.sign_out)
            form.addWidget(logout)
        page.show()
        self.update()

    def refresh_modes(self):
        if self.page is not None and not self.page.findChildren(QLineEdit):
            self.modes()

    def show_members(self):
        dialog = QDialog(self, Qt.Dialog | Qt.WindowStaysOnTopHint)
        dialog.setWindowTitle('团队用量 · 本周')
        layout = QVBoxLayout(dialog)
        layout.setContentsMargins(22, 18, 22, 18)
        for member in self.members:
            label = QLabel(member['label'] + ('  ·  我' if member['mine'] else ''))
            label.setTextFormat(Qt.PlainText)
            label.setStyleSheet('font-size:15px;font-weight:600')
            layout.addWidget(label)
            synced = member['synced']
            if synced:
                stamp = time.strftime('%m-%d %H:%M', time.localtime(synced))
                layout.addWidget(QLabel(f"{member['tokens']:,} Tokens   ·   个人估算剩余 {weekly_share(member['remaining'],self.pool_size)}"))
                layout.addWidget(QLabel('最近同步  ' + stamp))
            else:
                layout.addWidget(QLabel('本周尚未同步'))
            layout.addSpacing(12)
        layout.addWidget(QLabel(f'每人上限 {weekly_share(100,self.pool_size)}，数字以整周总额度为基准。'))
        close = QPushButton('关闭')
        close.clicked.connect(dialog.accept)
        layout.addWidget(close)
        self.member_dialog = dialog
        dialog.exec()
        self.member_dialog = None

    def restore_team(self):
        self.restore_pending = False
        try:
            saved = team_store.load(self.scope)
            if not saved:
                self.select_personal()
                if not self.demo: self.settings.setValue('teamRemembered/'+self.scope, False)
                self.logout_action.setVisible(False)
                return False
            if saved['account'] != self.scope:
                self.select_personal()
                self.tray.showMessage('已暂停团队同步', 'Codex 账号已变化，请退出团队账号再登录')
                return True
            team = Team(saved['project'], saved['key'])
            team.refresh = saved['refresh']
            team.account = saved['account']
        except Exception:
            self.select_personal()
            self.tray.showMessage('团队模式', '无法读取系统凭据，请重新登录')
            return False
        self.team = team
        self.begin_team()
        return True

    def begin_team(self, login=None):
        self.personal_action.setChecked(False)
        self.team_action.setChecked(True)
        self.team_logged_in = login is None
        self.team_next = 0
        self.team_info.setText('正在连接团队…')
        self.team_info.setVisible(True)
        self.team.account = self.scope
        self.team.stamp = self.snapshot.get('stamp')
        self.team.save_refresh = self.persist_team
        self.sync_team(login)
        self.refresh_modes()

    def persist_team(self, team):
        with self.session_lock:
            if not team.cancelled:
                team_store.save(team)

    def team_menu(self):
        self.team_action.setChecked(bool(self.team or self.restore_pending))
        if self.team:
            return
        if not self.demo and not self.scope:
            self.tray.showMessage('个人模式', '尚未确认 GPT 账号，团队同步已暂停')
            return
        if not self.week():
            self.tray.showMessage('团队模式', '请先连接 Codex 并等待周额度返回')
            return
        if not self.demo and self.logout_action.isVisible() and self.restore_team():
            self.refresh_modes()
            return
        if not self.expanded:
            self.expanded = True
            self.setFixedSize(350,350)
            self.keep_visible()
        self.show()
        self.modes(login=True)

    def login_form(self, form, page):
        epoch = self.scope_epoch
        saved = preset()
        note = QLabel(self.login_error or '同步 Token 数、周用量和重置时间。成员可见彼此邮箱及汇总用量。系统记住登录。')
        note.setStyleSheet('font-size:11px;color:' + ('#ffb678' if self.login_error else '#afc8bf'))
        note.setWordWrap(True)
        form.addWidget(note)
        fields = []
        for title in ('团队配置码或旧版项目 ID', '旧版公开密钥 · 配置码无需填写', '团队邮箱', '团队密码（请勿使用 GPT 密码）'):
            field = QLineEdit()
            field.setPlaceholderText(title)
            field.setStyleSheet('QLineEdit{background:#101e1b;padding:5px 9px;border-radius:8px} QLineEdit:focus{border:1px solid #68d8b3}')
            fields.append(field)
        fields[-1].setEchoMode(QLineEdit.Password)
        def changed(value):
            fields[1].setVisible(bool(value) and not value.startswith('quota2:'))
            fields[-1].clear()
        fields[0].textChanged.connect(changed)
        advanced = QPushButton('高级设置 · 其他项目')
        if saved:
            advanced.toggled.connect(lambda: fields[-1].clear())
            advanced.setCheckable(True)
            form.addWidget(advanced)
        for field in fields[:2]:
            form.addWidget(field)
            if saved:
                field.hide()
                advanced.toggled.connect(field.setVisible)
        fields[1].hide()
        advanced.toggled.connect(lambda on: fields[1].setVisible(on and bool(fields[0].text()) and not fields[0].text().startswith('quota2:')))
        for field in fields[2:]:
            form.addWidget(field)
        button = QPushButton('登录并同步   →')
        button.setStyleSheet('QPushButton{background:#85ebc6;color:#09251c;border:none;font-weight:600;padding:6px;border-radius:9px}')
        form.addWidget(button)
        def submit():
            if self.page is not page or self.team:
                return
            self.submit_login(epoch, fields, saved, advanced)
        button.clicked.connect(submit)
        fields[-1].returnPressed.connect(submit)

    def submit_login(self, epoch, fields, saved, advanced):
        if epoch != self.scope_epoch or not self.week() or (not self.demo and self.snapshot.get('stamp') != credential_stamp()):
            self.tray.showMessage('团队模式', '账号已变化，请重新登录')
            return
        project, key, email, password = [field.text() for field in fields]
        if saved and not advanced.isChecked():
            project, key = saved
        try:
            if project.strip().startswith('quota2:'):
                prefix, host, key = project.strip().split(':')
                project = prefix + ':' + host
            if not email.strip() or not password:
                raise ValueError()
            self.team = Team(project.strip(), key.strip())
        except ValueError:
            self.tray.showMessage('团队模式', '请检查项目 ID、公开密钥和登录信息')
            return
        self.login_error = ""
        self.begin_team((email.strip(), password))
        self.modes()

    def week(self):
        return next((w for w in (self.snapshot or {}).get('windows', [])
                     if w['duration'] == 10080 and w['reset'] > time.time()), None)

    def end_team(self):
        if getattr(self, "team", None):
            with self.session_lock:
                self.team.cancelled = True
        if self.member_dialog:
            self.member_dialog.reject()
        self.members = []
        self.members_action.setVisible(False)
        self.team = self.team_result = self.team_task = None
        self.team_action.setChecked(False)
        self.personal_action.setChecked(True)
        self.team_info.setVisible(False)
        self.notice_timer.stop()
        self.notice_session = None
        self.notice = ''
        self.refresh_modes()
        self.update()

    def clear_notice(self):
        self.notice = ''
        self.refresh_modes()
        self.update()

    def check_balance(self, remaining, member, reset):
        identity = f'{self.scope}:{self.team.project}\0{member.strip().lower()}'
        key = 'teamNotice/' + hashlib.sha256(identity.encode()).hexdigest()
        session = (key, reset)
        level = 3 if remaining <= 0 else 2 if remaining <= 10 else 1 if remaining <= 30 else 0
        saved = self.settings.value(key, '', type=str)
        previous = next((n for n in (1,2,3) if saved == f'{reset}:{n}'), 0)
        initial = self.notice_session != session
        if initial:
            self.notice_timer.stop()
            self.notice = ''
            self.notice_session = session
        if level <= previous:
            return
        self.settings.setValue(key, f'{reset}:{level}')
        if initial:
            return
        self.notice = ('本周个人份额预计已用完' if level == 3 else
                       '个人周份额预计剩余不超过 ' + ('10%' if level == 2 else '30%'))
        self.notice_timer.start(5000)

    def sync_team(self, login=None):
        if not self.team:
            return
        week = self.week()
        if login and not week:
            self.end_team()
            return
        if self.team_task:
            if not self.team_task.done():
                return
            task, self.team_task = self.team_task, None
            try:
                data = task.result()
                self.members = data.get('members') or []
                self.members_action.setVisible(bool(self.members))
                if not self.demo:
                    self.settings.setValue('teamActive/'+self.scope, True)
                    self.settings.setValue('teamRemembered/'+self.scope, True)
                    self.logout_action.setVisible(True)
                self.pool_size = 2 if data.get('size') == 2 else 3
                remaining = float(data['remaining'])
                if not self.demo:
                    member = next((m['label'] for m in self.members if m['mine']), data['name'])
                    self.check_balance(remaining, member, self.request_deadline)
                self.team_info.setText(f"{data['name']} · 估算剩余 {weekly_share(remaining,self.pool_size)} · {data['tokens']} tokens")
                self.refresh_modes()
                self.team_result = remaining
                self.result_deadline = self.request_deadline
                self.team_logged_in = True
            except Exception as exc:
                self.members_action.setVisible(False)
                self.team_result = None
                if isinstance(exc, TeamSyncError):
                    self.login_error = str(exc)
                    self.select_personal()
                    self.modes(login=True)
                    return
                if getattr(exc, 'code', None) in (400, 401, 403) and '/auth/' in getattr(exc, 'url', ''):
                    self.sign_out()
                    self.tray.showMessage('团队模式', '登录已失效或密码不正确，请重新登录')
                    return
                if not self.team_logged_in:
                    self.select_personal()
                    self.tray.showMessage('登录失败', '请检查团队配置、成员权限、网络及周重置时间')
                    return
                self.team_info.setText('同步失败 · 自动重试或退出后重新登录')
                self.refresh_modes()
            self.update()
        if not week or (not login and time.monotonic() < self.team_next):
            return
        if login:
            self.team_logged_in = False
            self.team_info.setText('正在登录团队…')
            self.team_info.setVisible(True)
        if self.team.deadline != int(week['reset']):
            self.team_result = None
        self.team_next = time.monotonic() + 60
        self.request_deadline = int(week["reset"])
        self.team_task = self.team_pool.submit(self.team.sync, week, login)

    def watch_screen(self, screen):
        screen.availableGeometryChanged.connect(self.reposition)
        screen.geometryChanged.connect(self.reposition)

    def reposition(self, *_):
        self.pixel_drag = None
        QTimer.singleShot(0, self.keep_visible)

    def keep_visible(self):
        self.place(self.pos())

    def place(self, point, screen=None):
        area = (screen or self.screen() or QApplication.primaryScreen()).availableGeometry()
        dest = QPoint(max(area.left(), min(point.x(), area.right()+1-self.width())),
                      max(area.top(), min(point.y(), area.bottom()+1-self.height())))
        if self.pos() != dest:
            self.move(dest)

    def set_motion(self, enabled):
        self.motion = enabled
        if not self.demo:
            self.settings.setValue('motion', enabled)
        self.sync_animation()
        self.update()

    def sync_animation(self):
        if self.motion and self.isVisible() and self.drag_origin is None:
            self.animation.start()
        else:
            self.animation.stop()

    def showEvent(self, event):
        super().showEvent(event)
        self.sync_animation()

    def hideEvent(self, event):
        self.animation.stop()
        self.pixel_drag = None
        self.drag_origin = None
        super().hideEvent(event)

    def reveal(self):
        """Bring the existing instance into the user's current desktop session."""
        self.force_visible_until = time.time() + 15
        self.show()
        self.setWindowState(self.windowState() & ~Qt.WindowState.WindowMinimized)
        self.keep_visible()
        self.raise_()
        self.activateWindow()
        QApplication.alert(self, 0)

    def refresh(self):
        if not self.demo and not self.busy:
            self.busy = True
            self.update()
            self.last_read = time.time()
            self.worker.commands.put((self.worker.generation, 'read', None))

    def probe(self):
        try:
            self.probes.put((host_running(), credential_stamp()))
        except (OSError, psutil.Error):
            self.probes.put(None)

    def tick(self):
        now = time.time()
        dirty = False
        if not self.demo and not self.probing and now-self.last_sync >= 2:
            self.last_sync = now
            self.probing = True
            self.pool.submit(self.probe)
        result = None
        if not self.probes.empty():
            result = self.probes.get_nowait()
            self.probing = False
        if result is not None:
            running, stamp = result
            should_show = running or os.environ.get('QUOTANOOK_ALWAYS_SHOW') == '1' or now < self.force_visible_until
            current = (should_show, stamp)
            if self.state and current != self.state and self.state[1] == stamp and self.team:
                # Minimizing the desktop is not a change of identity.
                self.state = current
                self.setVisible(should_show)
            if current != self.state:
                dirty = True
                self.bind_scope(None)
                self.state = current
                self.worker.generation += 1
                self.snapshot = None
                self.busy = False
                self.message = '正在连接…'
                self.worker.commands.put((self.worker.generation, 'stop', None))
                self.setVisible(current[0])
                if current[0]:
                    self.refresh()
            if (current[0] or self.team) and now-self.last_read >= 45:
                self.refresh()
        while not self.events.empty():
            generation, kind, value = self.events.get_nowait()
            dirty = True
            if generation != self.worker.generation:
                continue
            if kind == 'identity':
                self.bind_scope(None)
                self.snapshot = None
                self.message = '正在确认当前账号…'
                if not self.busy:
                    self.refresh()
                continue
            if kind == 'snapshot':
                if value.get('stamp') != credential_stamp():
                    self.bind_scope(None)
                    self.snapshot = None
                    self.busy = False
                    self.last_sync = 0
                    continue
                self.bind_scope(value.get('scope'))
                self.snapshot = value
                self.busy = False
                if self.message == '正在连接…':
                    self.message = '已连接 · 每 45 秒刷新'
            else:
                self.message = value
                if kind == 'error':
                    self.bind_scope(None)
                    self.snapshot = None
                    self.busy = False
        if self.restore_pending and self.week():
            self.restore_team()
        if self.team and not self.demo and self.team.stamp != credential_stamp():
            self.bind_scope(None)
            self.last_sync = 0
        if self.team:
            self.sync_team()
        if self.isVisible() and self.expanded and not self.motion:
            minutes = tuple(max(0, int(w['reset']-now))//60
                            for w in (self.snapshot or {}).get('windows', [])[:2])
            if minutes != self.countdown:
                self.countdown = minutes
                dirty = True
        if dirty and self.isVisible():
            self.update()

    def paintEvent(self, event):
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        boundary = QPainterPath()
        boundary.addRoundedRect(QRectF(self.rect()).adjusted(.5,.5,-.5,-.5), 24 if self.expanded else 20, 24 if self.expanded else 20)
        p.setClipPath(boundary)
        background = QLinearGradient(0,0,self.width(),self.height())
        background.setColorAt(0, QColor('#101d17'))
        background.setColorAt(.52, QColor('#10291f'))
        background.setColorAt(1, QColor('#0b0e0c'))
        p.fillPath(boundary, background)
        t = time.time() if self.motion else 0

        # Broad, slow-moving light fields remain visible without becoming busy.
        phase = (math.sin(t * .42) + 1) / 2 if self.motion else .35
        glow = QLinearGradient(self.width() * (phase - .45), 0,
                               self.width() * (phase + .55), self.height())
        glow.setColorAt(0, QColor(68, 190, 126, 0))
        glow.setColorAt(.5, QColor(82, 220, 151, 34 if self.expanded else 25))
        glow.setColorAt(1, QColor(68, 190, 126, 0))
        p.fillPath(boundary, glow)

        beam_x = -self.width() * .45 + (self.width() * 1.9) * ((t % 8) / 8) if self.motion else -99
        beam = QPainterPath()
        beam.moveTo(beam_x, -20)
        beam.lineTo(beam_x + 42, -20)
        beam.lineTo(beam_x - 20, self.height() + 20)
        beam.lineTo(beam_x - 62, self.height() + 20)
        beam.closeSubpath()
        p.fillPath(beam, QColor(150, 255, 195, 13))

        for i in range(18 if self.expanded else 10):
            x = ((i * .618 + t * (.012 + (i % 3) * .004)) % 1) * self.width()
            lane = ((i * 37) % 91) / 100
            y = 5 + lane * max(1, self.height() - 10) + math.sin(t * .7 + i) * 2
            p.setPen(Qt.PenStyle.NoPen)
            p.setBrush(QColor(178, 239, 198, 55 + (i % 4) * 14))
            radius = .65 + (i % 3) * .28
            p.drawEllipse(QPointF(x,y), radius, radius)

        p.setPen(QColor('#395146'))
        p.setBrush(Qt.BrushStyle.NoBrush)
        p.drawPath(boundary)
        def text(x,y,s,size=10,color='#eeeeee',weight=QFont.Weight.Normal):
            p.setPen(QColor(color))
            p.setFont(ui_font(size, weight))
            p.drawText(x,y,s)
        def bar(x,y,w,value):
            p.setPen(Qt.PenStyle.NoPen)
            p.setBrush(QColor('#3d403e'))
            p.drawRoundedRect(QRectF(x,y,w,5),2,2)
            fill = w*value/100
            if fill <= 0:
                return
            gradient = QLinearGradient(x,y,x+w,y)
            gradient.setColorAt(0,QColor('#47ad78'))
            gradient.setColorAt(1,QColor('#b8e8bf'))
            p.setBrush(gradient)
            p.drawRoundedRect(QRectF(x,y,fill,5),2,2)
            if self.motion:
                p.save()
                p.setClipRect(QRectF(x,y,fill,5))
                shine = x-20+(w+40)*((t%5)/5)
                glow = QLinearGradient(shine,y,shine+20,y)
                glow.setColorAt(0,QColor(255,255,255,0))
                glow.setColorAt(.5,QColor(255,255,255,110))
                glow.setColorAt(1,QColor(255,255,255,0))
                p.fillRect(QRectF(shine,y,20,5),glow)
                p.restore()
        text(15,26 if not self.expanded else 36,'Q',17,'#ffffff',QFont.Weight.Bold)
        windows = (self.snapshot or {}).get('windows',[])
        if self.team or self.restore_pending:
            windows = [display_window(w, True, getattr(self, 'result_deadline', None),
                                      self.team_result) for w in windows]
        for win in windows:
            if win.get('estimate'):
                win['amount'] = '待同步' if win['pending'] else weekly_share(win['remaining'],self.pool_size)
        if not self.expanded:
            if self.notice:
                text(42,25,self.notice,9,'#ffb754')
                p.end()
                return
            if not windows:
                text(45,25,'点击查看连接状态',10)
            for i,win in enumerate(windows[:2]):
                x=45+i*96
                text(x,18,self.label(win),8,'#b2bdb5')
                text(x+(29 if win.get("estimate") else 43),18,win.get("amount",f"{win['remaining']:.0f}%"),9 if win.get("estimate") else 10,'#ffffff',QFont.Weight.DemiBold)
                bar(x,26,80,win['remaining'])
        else:
            text(43,35,'Quota',16,'#ffffff',QFont.Weight.DemiBold)
            text(24,55,str((self.snapshot or {}).get('plan','')),9,'#929d96')
            for name, cx, glyph in (('refresh', 276, '↻'), ('collapse', 316, '⌃')):
                p.setPen(Qt.PenStyle.NoPen)
                p.setBrush(QColor(255,255,255,30 if self.hovered_control == name else 18))
                p.drawEllipse(QPointF(cx,28),14,14)
                p.setPen(QColor('#f2f6f3'))
                p.setFont(ui_font(12, QFont.Weight.DemiBold))
                p.drawText(QRectF(cx-14,14,28,28),Qt.AlignmentFlag.AlignCenter,glyph)
            text(141,33,'个人',10,'#ffffff' if self.page is None else '#95a49e')
            text(223,33,'团队',10,'#a9f2d3' if self.page is not None else '#95a49e')
            if self.page is not None:
                p.end()
                return
            for i,win in enumerate(windows[:2]):
                y=92+i*88
                text(24,y,'我的周份额（估算）' if win.get('estimate') else self.label(win),12,'#f5f7f5',QFont.Weight.Medium)
                amount = win.get('amount',f"{win['remaining']:.0f}%")
                text(210 if win.get('estimate') else 235,y,amount if win.get('pending') else amount+' 剩余',12,'#ffffff',QFont.Weight.DemiBold)
                bar(24,y+12,302,win['remaining'])
                if win.get('estimate'):
                    used = '—' if win['pending'] else weekly_share(100-win['remaining'],self.pool_size)
                    text(24,y+34,'已用 '+used,9,'#a0aaa3')
                    text(212,y+34,'个人上限 '+weekly_share(100,self.pool_size),9,'#a0aaa3')
                else:
                    text(24,y+34,f"已用 {100-win['remaining']:.0f}%",9,'#a0aaa3')
                    text(264,y+34,'总量 100%',9,'#a0aaa3')
                seconds=max(0,int(win['reset']-time.time()))
                text(24,y+51,f'{seconds//3600} 小时 {seconds%3600//60} 分后恢复',9,'#87928b')
            credits=(self.snapshot or {}).get('credits')
            selectable = bool((self.snapshot or {}).get('credit_items'))
            text(24,281,'重置卡 '+('暂未返回' if credits is None else str(credits)+' 张'),10)
            text(235,281,'处理中…' if self.busy else '使用重置卡',10,
                 '#bbc5bd' if selectable and not self.busy else '#626b65')
            if credits and not selectable:
                text(24,297,'服务未返回每张卡的明细，暂时无法安全选择。',7,'#c78a48')
            status = self.message[:33]
            if self.snapshot and self.message.startswith(('已连接', '正在连接')):
                updated = time.strftime('%H:%M', time.localtime(self.snapshot.get('updated', time.time())))
                status = f'实时连接 · 更新于 {updated}'
            text(24,311,status,8,'#8a958e')
            text(24,334,'刷新',9,'#a0aaa3')
            text(137,334,'动效 · 开' if self.motion else '动效 · 关',9,'#a0aaa3')
            text(295,334,'退出',9,'#a0aaa3')
        p.end()

    @staticmethod
    def label(win):
        if win.get('estimate'):
            return '周估'
        minutes=win['duration']
        return f'{minutes//1440} 天' if minutes>=1440 else f'{minutes//60} 小时'

    def mousePressEvent(self,event):
        if event.button() == Qt.MouseButton.LeftButton:
            self.drag_origin = (event.globalPosition(), self.pos())
            self.animation.stop()
            self.dragged = False
            self.pixel_drag = None
            if os.name == 'nt':
                try:
                    self.pixel_drag = PixelDrag(self)
                except OSError:
                    pass  # Retain Qt placement if native geometry is unavailable.

    def mouseMoveEvent(self,event):
        if self.drag_origin:
            point = event.globalPosition()
            delta = point - self.drag_origin[0]
            if not self.dragged and delta.manhattanLength() < 2:
                return
            self.dragged = True
            screen = QApplication.screenAt(point.toPoint())
            native = self.pixel_drag
            if native and screen == native.screen and self.devicePixelRatioF() == native.scale:
                if native.move(delta):
                    return
            # After a screen/DPI change the old physical offset is no longer valid.
            self.pixel_drag = None
            self.place(self.drag_origin[1] + delta.toPoint(), screen)
        elif self.expanded:
            x,y=event.position().x(),event.position().y()
            hovered = 'refresh' if 260<=x<=292 and 12<=y<=45 else ('collapse' if 300<=x<=332 and 12<=y<=45 else None)
            if hovered != self.hovered_control:
                self.hovered_control = hovered
                self.setCursor(Qt.CursorShape.PointingHandCursor if hovered else Qt.CursorShape.ArrowCursor)
                self.update()

    def leaveEvent(self,event):
        if self.drag_origin:
            return super().leaveEvent(event)
        self.hovered_control = None
        self.setCursor(Qt.CursorShape.ArrowCursor)
        self.update()
        super().leaveEvent(event)

    def mouseReleaseEvent(self,event):
        self.pixel_drag = None
        self.drag_origin = None
        self.sync_animation()
        if self.dragged or event.button()!=Qt.MouseButton.LeftButton:
            return
        x,y=event.position().x(),event.position().y()
        if self.expanded and 14<=y<=42 and 138<=x<=256:
            if (x>196) != self.mode_switch.isChecked():
                self.mode_switch.click()
            return
        if self.page is not None and y>=52:
            return
        if self.expanded and y>320:
            if 125 <= x <= 220: self.motion_action.toggle()
            elif x>270: self.quit()
            else: self.refresh()
        elif self.expanded and 257<y<292 and x>215 and (self.snapshot or {}).get('credit_items'):
            self.reset_credit()
        elif self.expanded and y<52 and 258<x<296:
            self.refresh()
        elif not self.expanded or (self.expanded and y<52 and x>298):
            center=self.x()+self.width()//2
            self.expanded=not self.expanded
            self.setFixedSize(350,350) if self.expanded else self.setFixedSize(240,40)
            self.modes()
            self.place(QPoint(center-self.width()//2,self.y()))

    def reset_credit(self):
        data=self.snapshot
        if self.demo or self.busy or not data or not data.get('account') or not (data.get('credits') or 0)>0:
            return
        dialog = ResetCreditDialog(data.get('credit_items') or [], self)
        if dialog.exec() == QDialog.DialogCode.Accepted and dialog.selected:
            request = dict(data)
            request['selected_credit'] = dialog.selected
            self.busy=True
            self.update()
            self.worker.commands.put((self.worker.generation,'reset',request))

    def quit(self):
        self.end_team()
        self.worker.done.set()
        if self.worker.session:
            self.worker.session.process.terminate()
        self.tray.hide()
        QApplication.quit()


if __name__=='__main__':
    app=QApplication(sys.argv)
    app.setApplicationName('Quota')
    app.setFont(ui_font(10))
    app.setQuitOnLastWindowClosed(False)
    if notify_existing_instance():
        sys.exit(0)
    QLocalServer.removeServer(INSTANCE_NAME)
    instance_server = QLocalServer()
    if not instance_server.listen(INSTANCE_NAME):
        sys.exit(1)
    island=Island('--demo' in sys.argv)
    def receive_activation():
        while instance_server.hasPendingConnections():
            connection = instance_server.nextPendingConnection()
            connection.waitForReadyRead(100)
            connection.readAll()
            island.reveal()
            connection.disconnectFromServer()
    instance_server.newConnection.connect(receive_activation)
    sys.exit(app.exec())
