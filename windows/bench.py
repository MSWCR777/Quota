"""Exercise a real desktop window without connecting to Codex."""
import statistics
import time
from PySide6.QtCore import QPoint, Qt, QTimer
from PySide6.QtTest import QTest
from main import QApplication, Island
app = QApplication([])
widget = Island(demo=True)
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
    samples=[]
    for _ in range(120):
        start=time.perf_counter()
        widget.repaint()
        samples.append((time.perf_counter()-start)*1000)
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
