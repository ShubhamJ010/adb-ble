// Embedded Python helper for MediaRemoteSource.
let mediaRemoteHelperScript = """
import ctypes, json, os, sys, threading
from ctypes import c_void_p, c_int, c_uint32, c_int64, c_double, c_ulong, c_char_p, c_bool, CFUNCTYPE, Structure, POINTER, byref

cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
mr = ctypes.CDLL("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote")
libobjc = ctypes.CDLL("/usr/lib/libobjc.A.dylib")
libdisp = ctypes.CDLL("/usr/lib/system/libdispatch.dylib")
libsystem = ctypes.CDLL("/usr/lib/libSystem.B.dylib")

_NSConcreteGlobalBlock = c_void_p.in_dll(libsystem, "_NSConcreteGlobalBlock")

class BlockDesc(Structure):
    _fields_ = [("reserved", c_ulong), ("size", c_ulong)]

BLOCK_FN = CFUNCTYPE(None, c_void_p, c_void_p)
class Block(Structure):
    _fields_ = [
        ("isa", c_void_p),
        ("flags", c_int),
        ("reserved", c_int),
        ("invoke", BLOCK_FN),
        ("descriptor", POINTER(BlockDesc)),
    ]

cf.CFStringCreateWithCString.argtypes = [c_void_p, c_char_p, c_uint32]
cf.CFStringCreateWithCString.restype = c_void_p
cf.CFStringGetCString.argtypes = [c_void_p, c_char_p, c_int64, c_uint32]
cf.CFStringGetCString.restype = c_bool
cf.CFStringGetLength.argtypes = [c_void_p]
cf.CFStringGetLength.restype = c_int64
cf.CFGetTypeID.argtypes = [c_void_p]
cf.CFGetTypeID.restype = c_ulong
cf.CFDictionaryGetCount.argtypes = [c_void_p]
cf.CFDictionaryGetCount.restype = c_int64
cf.CFDictionaryGetKeysAndValues.argtypes = [c_void_p, POINTER(c_void_p), POINTER(c_void_p)]
cf.CFNumberGetValue.argtypes = [c_void_p, c_int, c_void_p]
cf.CFNumberGetValue.restype = c_bool
cf.CFDateGetAbsoluteTime.argtypes = [c_void_p]
cf.CFDateGetAbsoluteTime.restype = c_double
cf.CFBooleanGetValue.argtypes = [c_void_p]
cf.CFBooleanGetValue.restype = c_bool
cf.CFNotificationCenterGetLocalCenter.restype = c_void_p
cf.CFNotificationCenterAddObserver.argtypes = [c_void_p, c_void_p, c_void_p, c_void_p, c_void_p, c_int64]
cf.CFRunLoopRun.argtypes = []

libobjc.sel_registerName.argtypes = [c_char_p]
libobjc.sel_registerName.restype = c_void_p
libobjc.objc_msgSend.argtypes = [c_void_p, c_void_p]
libobjc.objc_msgSend.restype = c_void_p
libobjc.object_getClass.argtypes = [c_void_p]
libobjc.object_getClass.restype = c_void_p
libobjc.class_respondsToSelector.argtypes = [c_void_p, c_void_p]
libobjc.class_respondsToSelector.restype = c_bool

libdisp.dispatch_get_global_queue.argtypes = [c_int64, c_ulong]
libdisp.dispatch_get_global_queue.restype = c_void_p
mr.MRMediaRemoteGetNowPlayingInfo.argtypes = [c_void_p, c_void_p]
mr.MRMediaRemoteGetNowPlayingClient.argtypes = [c_void_p, c_void_p]
mr.MRMediaRemoteRegisterForNowPlayingNotifications.argtypes = [c_void_p]
mr.MRMediaRemoteSendCommand.argtypes = [c_uint32, c_void_p]

STRING_TID = cf.CFStringGetTypeID()
NUMBER_TID = cf.CFNumberGetTypeID()
DATE_TID = cf.CFDateGetTypeID()
BOOL_TID = cf.CFBooleanGetTypeID()
UTF8 = 0x08000100
CF_FLOAT64 = 6
CF_EPOCH_OFFSET = 978307200.0
BLOCK_IS_GLOBAL = 1 << 28
CF_NOTIF_DELIVER_IMMEDIATELY = 4
CMD_REFETCH_DELAY_SEC = 0.6
FETCH_STALL_RESET_SEC = 2.0
SEL_BUNDLE_ID = libobjc.sel_registerName(b"bundleIdentifier")
Q = libdisp.dispatch_get_global_queue(0, 0)
DESC = BlockDesc(0, ctypes.sizeof(Block))

def cf_str(ptr):
    if not ptr:
        return None
    n = cf.CFStringGetLength(ptr)
    if n <= 0:
        return ""
    buf = ctypes.create_string_buffer(n * 4 + 1)
    if cf.CFStringGetCString(ptr, buf, len(buf), UTF8):
        return buf.value.decode("utf-8", "replace")
    return None

def cf_dict(d):
    if not d:
        return None
    count = cf.CFDictionaryGetCount(d)
    if count <= 0:
        return None
    keys = (c_void_p * count)()
    vals = (c_void_p * count)()
    cf.CFDictionaryGetKeysAndValues(d, keys, vals)
    out = {}
    for i in range(count):
        k = cf_str(keys[i])
        v = vals[i]
        if not k or not v:
            continue
        tid = cf.CFGetTypeID(v)
        if tid == STRING_TID:
            out[k] = cf_str(v)
        elif tid == NUMBER_TID:
            num = c_double()
            if cf.CFNumberGetValue(v, CF_FLOAT64, byref(num)):
                out[k] = num.value
        elif tid == DATE_TID:
            out[k] = cf.CFDateGetAbsoluteTime(v) + CF_EPOCH_OFFSET
        elif tid == BOOL_TID:
            out[k] = bool(cf.CFBooleanGetValue(v))
    return out or None

emit_lock = threading.Lock()
state_lock = threading.Lock()
state = {"busy": False, "dirty": False, "info": None, "gen": 0, "timer": None}

def write_payload(info, bundle_id):
    payload = {"info": info if info else None}
    if bundle_id:
        payload["bundleID"] = bundle_id
    line = json.dumps(payload) + "\\n"
    with emit_lock:
        sys.stdout.write(line)
        sys.stdout.flush()

def clear_timer():
    timer = state.get("timer")
    if timer is not None:
        timer.cancel()
        state["timer"] = None

def arm_stall_guard(gen):
    clear_timer()
    def on_timeout():
        with state_lock:
            if state["gen"] != gen or not state["busy"]:
                return
            info = state["info"]
            state["info"] = None
            again = state["dirty"]
            state["dirty"] = False
            state["busy"] = again
            state["timer"] = None
            next_gen = state["gen"] + 1 if again else state["gen"]
            if again:
                state["gen"] = next_gen
        write_payload(info, None)
        if again:
            with state_lock:
                arm_stall_guard(next_gen)
            mr.MRMediaRemoteGetNowPlayingInfo(Q, byref(INFO_BLK))
    timer = threading.Timer(FETCH_STALL_RESET_SEC, on_timeout)
    timer.daemon = True
    state["timer"] = timer
    timer.start()

def finish(bundle_id):
    with state_lock:
        clear_timer()
        info = state["info"]
        state["info"] = None
        again = state["dirty"]
        state["dirty"] = False
        state["busy"] = again
        next_gen = state["gen"] + 1 if again else state["gen"]
        if again:
            state["gen"] = next_gen
    write_payload(info, bundle_id)
    if again:
        with state_lock:
            arm_stall_guard(next_gen)
        mr.MRMediaRemoteGetNowPlayingInfo(Q, byref(INFO_BLK))

def on_client(_b, client_ptr):
    bid = None
    if client_ptr:
        cls = libobjc.object_getClass(client_ptr)
        if cls and libobjc.class_respondsToSelector(cls, SEL_BUNDLE_ID):
            bid = cf_str(libobjc.objc_msgSend(client_ptr, SEL_BUNDLE_ID))
    finish(bid)

def on_info(_b, info_ptr):
    info = cf_dict(info_ptr)
    with state_lock:
        state["info"] = info
    mr.MRMediaRemoteGetNowPlayingClient(Q, byref(CLIENT_BLK))

CLIENT_CB = BLOCK_FN(on_client)
INFO_CB = BLOCK_FN(on_info)
CLIENT_BLK = Block(ctypes.addressof(_NSConcreteGlobalBlock), BLOCK_IS_GLOBAL, 0, CLIENT_CB, ctypes.pointer(DESC))
INFO_BLK = Block(ctypes.addressof(_NSConcreteGlobalBlock), BLOCK_IS_GLOBAL, 0, INFO_CB, ctypes.pointer(DESC))

def fetch():
    with state_lock:
        if state["busy"]:
            state["dirty"] = True
            return
        state["busy"] = True
        state["gen"] += 1
        gen = state["gen"]
        arm_stall_guard(gen)
    mr.MRMediaRemoteGetNowPlayingInfo(Q, byref(INFO_BLK))

NOTIF_CB_TYPE = CFUNCTYPE(None, c_void_p, c_void_p, c_void_p, c_void_p, c_void_p)
def on_notif(_center, _obs, _name, _obj, _info):
    fetch()
NOTIF_CB = NOTIF_CB_TYPE(on_notif)

mr.MRMediaRemoteRegisterForNowPlayingNotifications(Q)
notif_name = cf.CFStringCreateWithCString(None, b"kMRMediaRemoteNowPlayingInfoDidChangeNotification", UTF8)
cf.CFNotificationCenterAddObserver(cf.CFNotificationCenterGetLocalCenter(), None, NOTIF_CB, notif_name, None, CF_NOTIF_DELIVER_IMMEDIATELY)

def stdin_loop():
    cmds = {"play": 0, "pause": 1, "next": 4, "prev": 5}
    for raw_line in sys.stdin:
        cmd = raw_line.strip()
        if cmd == "fetch":
            fetch()
            continue
        code = cmds.get(cmd)
        if code is not None:
            mr.MRMediaRemoteSendCommand(code, None)
            threading.Timer(CMD_REFETCH_DELAY_SEC, fetch).start()
    os._exit(0)

threading.Thread(target=stdin_loop, daemon=True).start()
fetch()
cf.CFRunLoopRun()
"""
