#!/usr/bin/env python3
"""One-time bridge for curl-manager upgrades; --stay preserves current paths.
Capture only this user's curl-manager child processes. No shell execution of
their arguments; the new native app validates and resumes them.
"""
from __future__ import annotations
import argparse, ctypes, fcntl, hashlib, json, os, shutil, signal, stat, struct, subprocess, sys, time, uuid
from pathlib import Path

PREFIX=["--disable","--globoff","--location","--fail","--show-error","--proto","=http,https","--proto-redir","=http,https"]
STATE=Path.home()/"Library/Application Support/curl-manager"
HANDOFF=STATE/"migration-handoff.json"

class Failure(RuntimeError): pass
def require(ok,msg):
    if not ok: raise Failure(msg)
def log(msg): print(msg,flush=True)

def write_state(path,data):
    tmp=path.with_name("."+path.name+"-"+uuid.uuid4().hex)
    try:
        with tmp.open("x",encoding="utf-8") as f:
            os.chmod(tmp,0o600);json.dump(data,f);f.flush();os.fsync(f.fileno())
        os.replace(tmp,path)
    finally:
        if tmp.exists():tmp.unlink()

def ps():
    out=subprocess.check_output(["/bin/ps","-axo","pid=,ppid=,uid=,stat=,comm="],text=True)
    rows={}
    for line in out.splitlines():
        parts=line.strip().split(None,4)
        if len(parts)==5:rows[int(parts[0])]=(int(parts[1]),int(parts[2]),parts[3],parts[4])
    return rows

def executable(pid):
    lib=ctypes.CDLL("/usr/lib/libproc.dylib",use_errno=True)
    lib.proc_pidpath.argtypes=[ctypes.c_int,ctypes.c_void_p,ctypes.c_uint32]
    lib.proc_pidpath.restype=ctypes.c_int
    buf=ctypes.create_string_buffer(4096)
    return os.fsdecode(buf.value) if lib.proc_pidpath(pid,buf,len(buf))>0 else ""

def parse_procargs(data):
    require(len(data)>=4,"Process argument record is truncated")
    argc=struct.unpack_from("i",data)[0]
    require(0<argc<65536,"Invalid process argument count")
    end=data.find(b"\0",4);require(end>=0,"Incomplete process executable path")
    pos=end+1
    while pos<len(data) and data[pos]==0:pos+=1
    values=[]
    for _ in range(argc):
        end=data.find(b"\0",pos);require(end>=0,"Incomplete process argument record")
        values.append(os.fsdecode(data[pos:end]));pos=end+1
    return values

def argv(pid):
    libc=ctypes.CDLL(None,use_errno=True)
    libc.sysctl.argtypes=[ctypes.POINTER(ctypes.c_int),ctypes.c_uint,ctypes.c_void_p,ctypes.POINTER(ctypes.c_size_t),ctypes.c_void_p,ctypes.c_size_t]
    libc.sysctl.restype=ctypes.c_int
    mib=(ctypes.c_int*3)(1,49,pid) # CTL_KERN, KERN_PROCARGS2
    n=ctypes.c_size_t(0)
    # kern.argmax supplies a safe upper bound; process-specific size queries
    # are not supported on all macOS releases.
    cap=ctypes.c_int(0);cap_len=ctypes.c_size_t(ctypes.sizeof(cap))
    libc.sysctlbyname.argtypes=[ctypes.c_char_p,ctypes.c_void_p,ctypes.POINTER(ctypes.c_size_t),ctypes.c_void_p,ctypes.c_size_t]
    require(libc.sysctlbyname(b"kern.argmax",ctypes.byref(cap),ctypes.byref(cap_len),None,0)==0 and cap.value>0,"Cannot query process argument capacity")
    buf=ctypes.create_string_buffer(cap.value);n.value=cap.value
    require(libc.sysctl(mib,3,buf,ctypes.byref(n),None,0)==0,"Cannot read this cURL process's arguments; nothing was stopped")
    return parse_procargs(buf.raw[:n.value])

def working_directory(pid):
    out=subprocess.check_output(["/usr/sbin/lsof","-a","-p",str(pid),"-d","cwd","-Fn"],text=True,stderr=subprocess.DEVNULL)
    dirs=[line[1:] for line in out.splitlines() if line.startswith("n")]
    require(len(dirs)==1 and Path(dirs[0]).is_dir(),"Cannot determine original working directory")
    return dirs[0]

def manager_args(args):
    require(args and Path(args[0]).name=="curl","Not a cURL command")
    a=args[1:]
    require(a[:len(PREFIX)]==PREFIX and len(a)>=len(PREFIX)+4 and a[-4]=="--output" and a[-2]=="--url","Not a supported curl-manager command")
    require(Path(a[-3]).is_absolute() and a[-1].startswith(("https://","http://")),"Unexpected output or URL")
    return a

def discover():
    rows=ps();result=[]
    for pid,(ppid,uid,procstate,comm) in rows.items():
        if uid!=os.getuid() or procstate.startswith("Z") or Path(comm).name!="curl":continue
        parent=rows.get(ppid)
        if not parent or parent[1]!=uid or not executable(ppid).endswith("/CurlManager.app/Contents/MacOS/CurlManager"):continue
        if Path(executable(pid)).name!="curl":continue
        args=manager_args(argv(pid))
        result.append(dict(id=str(uuid.uuid4()),pid=pid,parent=ppid,args=args,directory=working_directory(pid),
                           source=args[-3],stage="captured",size=0,completed=False))
    return result

def regular(path):
    try:return stat.S_ISREG(path.lstat().st_mode)
    except FileNotFoundError:return False

def choose_folder():
    r=subprocess.run(["/usr/bin/osascript","-e",'POSIX path of (choose folder with prompt "Move active curl-manager downloads to:")'],text=True,capture_output=True)
    require(r.returncode==0,"Folder selection cancelled; no downloads stopped.")
    return Path(r.stdout.strip()).resolve(strict=True)

def confirm(count,folder):
    message=f"Move {count} active download(s) to {folder}? Downloads will pause while partial files are copied and verified. Original partial files are removed only after a verified copy. The updated app will resume them."
    script='on run argv\n display dialog (item 1 of argv) buttons {"Cancel", "Move & Resume"} default button "Move & Resume" cancel button "Cancel"\nend run'
    r=subprocess.run(["/usr/bin/osascript","-e",script,message],capture_output=True)
    require(r.returncode==0,"Migration cancelled; no downloads stopped.")

def same_process(entry):
    row=ps().get(entry["pid"])
    if row is None or row[2].startswith("Z"):return False
    if row[1]!=os.getuid() or Path(row[3]).name!="curl":return False
    try:
        matching=manager_args(argv(entry["pid"]))==entry["args"]
    except Failure:
        again=ps().get(entry["pid"])
        if again is None or again[2].startswith("Z"):return False
        raise Failure("Cannot verify the existing cURL PID; refusing to touch its file")
    if not matching:return False
    require(row[0]==entry["parent"] and executable(entry["parent"]).endswith("/CurlManager.app/Contents/MacOS/CurlManager"),
            "The original cURL process is still running but its manager changed; refusing to touch its file")
    return True

def hash_file(path):
    h=hashlib.sha256()
    with path.open("rb") as f:
        for b in iter(lambda:f.read(4*1024*1024),b""):h.update(b)
    return h.hexdigest()

def publish_exclusive(tmp,dest):
    if sys.platform=="darwin":
        libc=ctypes.CDLL(None,use_errno=True)
        libc.renamex_np.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_uint]
        libc.renamex_np.restype=ctypes.c_int
        if libc.renamex_np(os.fsencode(tmp),os.fsencode(dest),4)!=0: # RENAME_EXCL
            raise OSError(ctypes.get_errno(),"Cannot publish verified destination without overwriting")
    else:
        os.link(tmp,dest);tmp.unlink()

def copy_verified(source,dest,progress=lambda n:None):
    if not source.exists():
        require(not dest.exists() and not dest.is_symlink(),"Destination already exists")
        return 0,None
    require(regular(source),"Source is not an ordinary file")
    before=source.stat()
    if dest.exists() or dest.is_symlink():
        # Recovery after a crash between publishing a copy and journaling it.
        require(regular(dest) and dest.stat().st_size==before.st_size and hash_file(dest)==hash_file(source),"Existing destination does not match source; nothing overwritten")
        return before.st_size,before
    tmp=dest.with_name(".curl-manager-migration-"+uuid.uuid4().hex+".part")
    h=hashlib.sha256();size=0
    try:
        with source.open("rb") as inp,tmp.open("xb") as out:
            for block in iter(lambda:inp.read(4*1024*1024),b""):
                out.write(block);h.update(block);size+=len(block);progress(size)
            out.flush();os.fsync(out.fileno())
        after=source.stat()
        require((before.st_ino,before.st_size,before.st_mtime_ns)==(after.st_ino,after.st_size,after.st_mtime_ns),"Source changed while copying")
        require(size==before.st_size and hash_file(tmp)==h.hexdigest(),"Copied bytes did not verify")
        publish_exclusive(tmp,dest)
        return size,before
    finally:
        if tmp.exists():tmp.unlink()

def history_completed(path):
    try:
        rows=json.loads((STATE/"history.json").read_text())
        return next((r.get("status")=="completed" for r in rows if r.get("path")==path),False)
    except (OSError,ValueError,TypeError):return False

def migrate(entries,state,folder):
    # Capture every argument and persist before stopping ANY process.
    for item in entries:
        if item["stage"]!="captured":continue
        if same_process(item):
            log("Pausing "+Path(item["source"]).name)
            try:os.kill(item["pid"],signal.SIGTERM)
            except ProcessLookupError:pass
        deadline=time.monotonic()+12
        while same_process(item) and time.monotonic()<deadline:time.sleep(.1)
        require(not same_process(item),"cURL did not exit; original file has not been touched")
        time.sleep(.25)
        item["completed"]=history_completed(item["source"])
        item["stage"]="stopped";write_state(HANDOFF,state)
    for item in entries:
        if item["stage"]=="ready":continue
        src=Path(item["source"]);dst=Path(item["destination"])
        folder=dst.parent
        device=item.get("device",state["device"])
        require(folder.is_dir() and folder.stat().st_dev==device,"Selected volume is unavailable")
        if src==dst:
            require(not src.is_symlink() and (not src.exists() or regular(src)),"Partial file is not an ordinary file")
            item.update(size=src.stat().st_size if src.exists() else 0,stage="ready")
            write_state(HANDOFF,state)
            log("Checkpointed "+src.name+" at its existing destination.")
            continue
        log("Copying and verifying "+src.name)
        last=[0.0]
        def progress(n):
            if time.monotonic()-last[0]>1:
                log(f"  {n/1048576:,.1f} MiB copied");last[0]=time.monotonic()
        size,before=copy_verified(src,dst,progress)
        require(folder.is_dir() and folder.stat().st_dev==device,"Destination volume changed; the original was retained")
        item.update(size=size,stage="ready");write_state(HANDOFF,state)
        if before is not None:
            try:
                after=src.stat()
                if (before.st_ino,before.st_size,before.st_mtime_ns)==(after.st_ino,after.st_size,after.st_mtime_ns) and regular(dst) and dst.stat().st_size==size and folder.stat().st_dev==device:
                    src.unlink();log("Verified copy; original removed.")
                else:log("Original changed; retained for safety.")
            except OSError:log("Verified copy saved; original could not be removed.")
    state["ready"]=True;write_state(HANDOFF,state)

def main():
    p=argparse.ArgumentParser(description=__doc__);options=p.add_mutually_exclusive_group();options.add_argument("--folder",type=Path);options.add_argument("--stay",action="store_true",help="Pause and preserve active downloads at their current paths");args=p.parse_args()
    require(sys.platform=="darwin","Run this helper on your Mac.")
    require(not STATE.is_symlink(),"Unsafe application-support directory")
    STATE.mkdir(parents=True,exist_ok=True,mode=0o700);os.chmod(STATE,0o700)
    require(not (STATE/"migration.lock").is_symlink(),"Unsafe migration lock")
    with (STATE/"migration.lock").open("a") as lock:
        try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:raise Failure("A migration is already running.")
        require(not HANDOFF.is_symlink(),"Unsafe migration handoff")
        if HANDOFF.exists():
            state=json.loads(HANDOFF.read_text());require(state.get("format")==1,"Unrecognized migration handoff")
            if state.get("ready"):
                if args.stay:
                    pending=state["entries"]
                    new=[item for item in discover() if item["source"] not in {e["destination"] for e in pending}]
                    for item in new:
                        src=Path(item["source"]);require(src.parent.is_dir(),"Original volume missing")
                        require(not src.is_symlink() and (not src.exists() or regular(src)),"Source is not an ordinary file")
                        item.update(destination=str(src),device=src.parent.stat().st_dev)
                    if new:
                        state["entries"]+=new;state["ready"]=False;write_state(HANDOFF,state)
                    else:
                        log("Checkpoint already ready; update the app.");return
                else:
                    log("Migration is already ready. Use curl-manager → Check for Updates.");return
            folder=Path(state["folder"]);entries=state["entries"]
        else:
            entries=discover()
            if not entries:
                log("No active curl-manager transfers to checkpoint. You can update the app.");return
            if args.stay:
                folder=Path(entries[0]["source"]).parent
                for item in entries:
                    src=Path(item["source"]);require(src.parent.is_dir(),"Original volume missing")
                    require(not src.is_symlink() and (not src.exists() or regular(src)),"Source is not an ordinary file")
                    item.update(destination=str(src),device=src.parent.stat().st_dev)
            else:
                folder=(args.folder.resolve(strict=True) if args.folder else choose_folder());require(folder.is_dir(),"Select a directory")
                names=set();needed=0
                for item in entries:
                    src=Path(item["source"]);dst=folder/src.name
                    require(src.resolve()!=dst.resolve(),"A transfer is already in that folder")
                    require(dst.name.casefold() not in names and not dst.exists() and not dst.is_symlink(),"Destination filename conflict: "+dst.name)
                    require(not src.is_symlink() and (not src.exists() or regular(src)),"Source is not an ordinary file")
                    names.add(dst.name.casefold());item["destination"]=str(dst)
                    if src.exists():needed+=src.stat().st_size
                require(shutil.disk_usage(folder).free>=needed,"Not enough free space for the partial files")
                confirm(len(entries),folder)
            state=dict(format=1,ready=False,folder=str(folder),device=folder.stat().st_dev,entries=entries)
            write_state(HANDOFF,state)
        migrate(entries,state,folder)
    log("Migration ready. Select curl-manager → Check for Updates. The updated app will resume the checkpointed files.")

if __name__=="__main__":
    try:main()
    except (Failure,OSError,ValueError,subprocess.SubprocessError) as e:
        print("Migration stopped safely: "+str(e),file=sys.stderr);sys.exit(1)
