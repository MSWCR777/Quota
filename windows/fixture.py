import sys,time
from main import Island, ResetCreditDialog, QApplication, QTimer
from PySide6.QtCore import Qt
from PySide6.QtWidgets import QWidget,QLabel,QVBoxLayout
from PySide6.QtGui import QFont
app=QApplication([])
app.setQuitOnLastWindowClosed(False)
if "workspace" in sys.argv:
    panel=QWidget()
    panel.setWindowTitle("Quota  ·  Codex 额度岛")
    panel.setStyleSheet("background:#101915;color:#e3f9ee;")
    layout=QVBoxLayout(panel)
    layout.addStretch(2)
    for line,size,color in [("Q  U  O  T  A",18,"#76d69e"),("用多少，还剩多少？",37,"#ebfff4"),("Codex   /   5 小时   +   7 天",16,"#9baea1")]:
        label=QLabel(line)
        label.setStyleSheet(f"font:600 {size}px 'Microsoft YaHei UI';color:{color};padding:6px;")
        label.setAlignment(Qt.AlignCenter)
        layout.addWidget(label)
    layout.addStretch(1)
    panel.setGeometry(115,120,1370,670)
    panel.show()
else:
    import main
    if "testhost" in sys.argv:
        import win32gui as gui
        def visible():
            h=gui.FindWindow(None,'Quota  ·  Codex 额度岛')
            return h and gui.IsWindowVisible(h) and not gui.IsIconic(h)
        main.host_running=visible
    main.credential_stamp=lambda:0
    main.Worker.start=lambda self:None
    class Offline(Island):
        def refresh(self):
            self.last_read=time.time()
            self.busy=False
            self.snapshot={'windows':[{'duration':300,'remaining':78,'reset':self.last_read+8020},{'duration':10080,'remaining':54,'reset':self.last_read+298800}],'plan':'Plus','credits':2,'account':'offline','credit_items':[{'id':'one','expires':self.last_read+864000},{'id':'two','expires':self.last_read+1728000}]}
            self.message='已连接'
            self.update()
        def reset_credit(self):
            dialog=ResetCreditDialog(self.snapshot['credit_items'],self)
            dialog.setWindowFlag(Qt.WindowType.WindowStaysOnTopHint,True)
            QTimer.singleShot(90, dialog.raise_)
            dialog.move(self.x()-5,self.y()+20)
            dialog.exec()
    widget=Offline()
sys.exit(app.exec())
