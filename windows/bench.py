"""Exercise a real desktop window without connecting to Codex."""
import statistics
import psutil
import time
from PySide6.QtCore import QPoint, Qt, QTimer
from PySide6.QtTest import QTest
from main import QApplication, Island, host_running

def pixel_walk(widget):
    """Inject a one-device-pixel path and measure HWND position, not handler speed."""
    import ctypes
    from ctypes import wintypes
    from PySide6.QtCore import QEvent, QPointF
    from PySide6.QtGui import QMouseEvent
    hwnd = wintypes.HWND(int(widget.winId()))
    rect = wintypes.RECT()
    def left():
        assert ctypes.windll.user32.GetWindowRect(hwnd, ctypes.byref(rect))
        return rect.left
    ratio = widget.devicePixelRatioF()
    origin = left()
    start = QPoint(70, 20)
    cursor = QPointF(widget.mapToGlobal(start))
    QTest.mousePress(widget, Qt.LeftButton, pos=start)
    positions = []
    widget.paints = 0
    for dx in list(range(1, 101)) + list(range(99, -1, -1)):
        point = cursor + QPointF(dx / ratio, 0)
        event = QMouseEvent(QEvent.MouseMove, widget.mapFromGlobal(point), point,
                            Qt.NoButton, Qt.LeftButton, Qt.NoModifier)
        QApplication.sendEvent(widget, event)
        app.processEvents()
        positions.append(left() - origin)
    QTest.mouseRelease(widget, Qt.LeftButton, pos=start)
    steps = [abs(b-a) for a,b in zip(positions[8:], positions[9:])]
    print("PIXELS", ratio, widget.expanded, "stalls", steps.count(0),
          "max_step", max(steps), "end", positions[-1], "paints", widget.paints, flush=True)


    assert set(steps) == {1} and positions[-1] == 0, positions

class Meter(Island):
    paints = 0

    def paintEvent(self, event):
        self.paints += 1
        super().paintEvent(event)

# Limit only this test process, never the installed app or the runner itself.
process = psutil.Process()
if hasattr(process, "cpu_affinity"):
    process.cpu_affinity(process.cpu_affinity()[:1])
    print("CPU affinity", process.cpu_affinity(), flush=True)
print("HOST", host_running(), flush=True)
app = QApplication([])
widget = Meter(demo=True)
widget.show()
QTest.qWait(300)
area = widget.screen().availableGeometry()
def drag(start,end):
    QTest.mousePress(widget,Qt.LeftButton,pos=start)
    QTest.mouseMove(widget,end)
    QTest.mouseRelease(widget,Qt.LeftButton,pos=start)
    app.processEvents()
drag(QPoint(90,30),QPoint(90,1))
print('TOP',widget.y(),area.top(),flush=True)
assert abs(widget.y()-area.top()) <= 1, widget.geometry()
for expanded in (False,True):
    if expanded:
        QTest.mouseClick(widget, Qt.LeftButton, pos=QPoint(55,19))
    assert widget.expanded==expanded
    print('Scale', widget.devicePixelRatioF(), flush=True)
    for corner in (area.topLeft(), area.topRight(), area.bottomLeft(), area.bottomRight()):
        start = QPoint(80,20)
        drag(start, widget.mapFromGlobal(corner))
        assert widget.expanded == expanded
        assert area.adjusted(-1,-1,1,1).contains(widget.geometry()), widget.geometry()
        assert widget.geometry().adjusted(-1,-1,1,1).contains(corner), widget.geometry()
    if not expanded:
        QTest.mouseClick(widget, Qt.LeftButton, pos=QPoint(55,19))
        assert area.adjusted(-1,-1,1,1).contains(widget.geometry()), widget.geometry()
        QTest.mouseClick(widget, Qt.LeftButton, pos=QPoint(315,25))
    widget.move(area.center()-widget.rect().center())
    app.processEvents()
    pixel_walk(widget)
    samples=[]
    for _ in range(120):
        start=time.perf_counter()
        widget.repaint()
        samples.append((time.perf_counter()-start)*1000)
    for motion in (True, False):
        widget.set_motion(motion)
        QTest.qWait(200)
        widget.paints = 0
        cpu = time.process_time()
        QTest.qWait(3000)
        print("IDLE", expanded, motion, widget.paints, round((time.process_time()-cpu)*1000), flush=True)
        assert widget.paints > 5 if motion else widget.paints <= 2
    widget.set_motion(True)
    QTest.mousePress(widget, Qt.LeftButton, pos=QPoint(60,20))
    assert not widget.animation.isActive()
    delays = []
    for i in range(100):
        start = time.perf_counter()
        QTest.mouseMove(widget, QPoint(65 if i < 50 else 55,20))
        app.processEvents()
        delays.append((time.perf_counter()-start)*1000)
    QTest.mouseRelease(widget, Qt.LeftButton, pos=QPoint(60,20))
    assert widget.animation.isActive()
    print("DRAG p95_ms", sorted(delays)[94], flush=True)
    widget.set_motion(False)
    beat=QTimer()
    beat.setTimerType(Qt.PreciseTimer)
    points=[]
    beat.timeout.connect(lambda:points.append(time.perf_counter()))
    beat.start(10)
    start=time.process_time()
    QTest.qWait(2500)
    beat.stop()
    print('BENCH',expanded,'paint_ms_p50_p95',round(statistics.median(samples),3),round(sorted(samples)[113],3),
          'CPU_ms_2500',round(1000*(time.process_time()-start)), 'max_tick_ms',round(1000*max(b-a for a,b in zip(points,points[1:]))),flush=True)
widget.tray.hide()
widget.close()
