import ctypes, subprocess, os, time, math, base64, sys
user=ctypes.windll.user32
user.SetProcessDPIAware()
import win32gui as gui, win32api as api, win32con as con
from PIL import Image, ImageDraw
import mss, imageio_ffmpeg, psutil
mode=api.EnumDisplaySettings(None,con.ENUM_CURRENT_SETTINGS)
for w,h in [(1600,900),(1366,768),(1280,720)]:
    mode.PelsWidth=w;mode.PelsHeight=h
    if api.ChangeDisplaySettings(mode,0)==0:break
time.sleep(1)
W,H=api.GetSystemMetrics(0),api.GetSystemMetrics(1)
print("SIZE",W,H,flush=True)
sct=mss.mss()
def grab():
    shot=sct.grab(dict(left=0,top=0,width=W,height=H))
    return Image.frombytes('RGB',(W,H),shot.bgra,'raw','BGRX')
def windows():
    wins=[]
    def visit(h,_):
        if gui.IsWindowVisible(h) and gui.GetWindowText(h):
            pid=gui.GetWindowThreadProcessId(h)[1] if hasattr(gui,'GetWindowThreadProcessId') else userpid(h)
            try: name=psutil.Process(pid).name().lower()
            except psutil.Error:return
            if name=='codex.exe':wins.append((h,name,gui.GetWindowRect(h)))
    gui.EnumWindows(visit,None)
    return wins
def userpid(h):
    pid=ctypes.c_ulong()
    user.GetWindowThreadProcessId(h,ctypes.byref(pid))
    return pid.value

real=bool(windows())
print('OFFICIAL',real,flush=True)
def clean(h,_):
    if gui.IsWindowVisible(h) and gui.GetWindowText(h) and gui.GetClassName(h) not in ('Progman','WorkerW','Shell_TrayWnd') and not any(h==v[0] for v in windows()):gui.ShowWindow(h,con.SW_HIDE)
gui.EnumWindows(clean,None)
if real:client=windows()[0][0]
else:
    host=subprocess.Popen([sys.executable,'fixture.py','workspace'])
    time.sleep(4)
    client=gui.FindWindow(None,'Quota  ·  Codex 额度岛')
assert client
gui.ShowWindow(client,con.SW_RESTORE)
gui.SetWindowPos(client,con.HWND_TOP,104,100,1392,700,con.SWP_SHOWWINDOW)
time.sleep(1)
left,top,right,bottom=gui.GetWindowRect(client)
proc=subprocess.Popen([sys.executable,'fixture.py','official' if real else 'testhost'],env=dict(os.environ,QT_SCALE_FACTOR="1"))
time.sleep(6)
def visible():
    h=gui.FindWindow(None,'Quota')
    return bool(h and gui.IsWindowVisible(h))
C=W//2
assert visible()
def click(x,y):
    api.SetCursorPos((x,y));time.sleep(.15)
    api.mouse_event(2,0,0,0,0);time.sleep(.15);api.mouse_event(4,0,0,0,0)
click(C,30);time.sleep(5)
click(C+100,289);time.sleep(2)
api.keybd_event(27,0,0,0);api.keybd_event(27,0,2,0);time.sleep(1)
if gui.GetWindowRect(gui.FindWindow(None,'Quota'))[2]-gui.GetWindowRect(gui.FindWindow(None,'Quota'))[0]>300:
    click(C+140,40)
time.sleep(1)
gui.ShowWindow(client,con.SW_MINIMIZE)
time.sleep(3)
gui.EnumWindows(lambda h,_:gui.ShowWindow(h,con.SW_HIDE) if gui.GetClassName(h) in ("ConsoleWindowClass","CASCADIA_HOSTING_WINDOW_CLASS") else None,None)
print('INITIAL',visible(),flush=True)
dx=390;dy=185
path=[(0,C+250,586),(1.65,C+220,H-21),(2,C+220,H-21),(4,C-54,41),(5,C-54,41),(6.4,C+61,41),(7,C+61,41),
(7.9,C+25,31),(8.6,C+25,31),(10,C+85,135),(11.5,C-30,153),(13,C-26,243),(14.5,C+100,40),(15,C+100,40),
(16.6,C+104,288),(17,C+104,288),(18,C+40,172),(19.2,C+40,202),(20.8,C-104,378),(21.9,C-104,378),
(23,C-47,45),(23.5,C-47,45),(25.5,C-47+dx,45+dy),(26,C-47+dx,45+dy),(27,C+140+dx,40+dy),(27.4,C+140+dx,40+dy),
(28.5,C+dx,31+dy),(29,C+dx,31+dy),(30.4,C+dx,31),(31,C+dx,31),
(32,right-118,top+17),(32.6,right-118,top+17),(35.6,C+220,H-22),(36,C+220,H-22),(38,C+dx,31),(38.6,C+dx,31),(40,C,31),(40.5,C,31),(41.5,C+40,31),(42,C+40,31),(44,C+141,40),(44.8,C+141,40),(46,C+227,169),(50,C+300,253)]
events=[]
for a,b in [(8.2,8.35),(14.7,14.85),(16.75,16.9),(23.3,25.8),(27.1,27.3),(28.8,30.65),(38.4,40.3),(41.7,41.85),(44.3,44.5)]:
    events.extend([(a,2),(b,4)])
def position(t):
    for (a,x,y),(b,u,v) in zip(path,path[1:]):
        if t<=b:
            r=(t-a)/(b-a);r=r*r*(3-2*r)
            return round(x+(u-x)*r),round(y+(v-y)*r)
    return path[-1][1:]
fps=30
enc=subprocess.Popen([imageio_ffmpeg.get_ffmpeg_exe(),'-loglevel','error','-y','-f','rawvideo','-pix_fmt','rgb24','-s',f'{W}x{H}','-r',str(fps),'-i','-','-c:v','libx264','-preset','veryfast','-crf','16','-pix_fmt','yuv420p','cloud.mp4'],stdin=subprocess.PIPE)
sct=mss.mss()
start=time.perf_counter()
last=-1
for i in range(49*fps):
    t=i/fps
    time.sleep(max(0,start+t-time.perf_counter()))
    if i in (54,1074):
        gui.ShowWindow(client,con.SW_RESTORE)
        gui.SetWindowPos(client,con.HWND_TOP,0,0,0,0,con.SWP_NOMOVE|con.SWP_NOSIZE|con.SWP_SHOWWINDOW)
        last=t
    if i==972:
        gui.ShowWindow(client,con.SW_MINIMIZE)
        last=t
    if i in (30,150,300,560,780,930,1065,1140,1290,1410):
        h=gui.FindWindow(None,"Quota")
        print("STATE",t,visible(),gui.GetWindowRect(h) if h else None,flush=True)
    if i==642:
        api.keybd_event(27,0,0,0);api.keybd_event(27,0,2,0)
        last=t
    api.SetCursorPos(position(t))
    while events and events[0][0]<=t:
        when,flag=events.pop(0)
        api.mouse_event(flag,0,0,0,0)
        if flag==2:last=t
    x,y=api.GetCursorPos()
    frame=grab()
    d=ImageDraw.Draw(frame)
    if t-last<.35:
        r=int(6+42*(t-last))
        d.ellipse((x-r,y-r,x+r,y+r),outline='#f8a8e5',width=2)
    d.polygon([(x+dx,y+dy) for dx,dy in [(0,0),(1,20),(6,15),(11,23),(15,21),(10,13),(18,13)]],fill='white',outline='#141129',width=1)
    enc.stdin.write(frame.tobytes())
enc.stdin.close()
assert enc.wait()==0
proc.terminate()
print('recorded seconds',time.perf_counter()-start)
os.makedirs('../dist/Quota',exist_ok=True)
os.replace("cloud.mp4","../dist/Quota/cloud.mp4")
