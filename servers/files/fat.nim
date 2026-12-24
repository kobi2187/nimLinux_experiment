# SPDX-License-Identifier: GPL-2.0
## The FAT file system inside the file server: FatFs (vendor/fatfs) over the disk port. Every call opens, works and closes,
## so nothing is left half done between two requests. Paths have been checked (file_path.nim) before they come here.
import file_wire

const Root = currentSourcePath()[0 .. ^("servers/files/fat.nim".len + 1)]
{.passC: "-I" & Root & "vendor/fatfs -I" & Root & "libnimix".}
{.compile: "../../vendor/fatfs/ff.c".}
{.compile: "../../vendor/fatfs/ffunicode.c".}
{.compile: "diskio_port.c".}

type
  FatVolume {.importc: "FATFS", header: "ff.h".} = object
  FatFile {.importc: "FIL", header: "ff.h".} = object
  FatDir {.importc: "DIR", header: "ff.h".} = object
  FatInfo {.importc: "FILINFO", header: "ff.h".} = object
    fsize {.importc: "fsize".}: uint32
    fattrib {.importc: "fattrib".}: uint8
    fname {.importc: "fname".}: array[256, char]
  FatResult {.importc: "FRESULT", header: "ff.h".} = enum     # ff.h's own names and numbers
    frOk, frDiskErr, frIntErr, frNotReady, frNoFile, frNoPath, frInvalidName, frDenied, frExist, frInvalidObject,
    frWriteProtected, frInvalidDrive, frNotEnabled, frNoFilesystem, frMkfsAborted, frTimeout, frLocked, frNotEnoughCore,
    frTooManyOpenFiles, frInvalidParameter

proc f_mount(v: ptr FatVolume; path: cstring; now: uint8): cint {.importc, header: "ff.h".}
proc f_open(f: ptr FatFile; path: cstring; mode: uint8): cint {.importc, header: "ff.h".}
proc f_close(f: ptr FatFile): cint {.importc, header: "ff.h".}
proc f_read(f: ptr FatFile; buf: pointer; n: cuint; got: ptr cuint): cint {.importc, header: "ff.h".}
proc f_write(f: ptr FatFile; buf: pointer; n: cuint; done: ptr cuint): cint {.importc, header: "ff.h".}
proc f_lseek(f: ptr FatFile; at: uint32): cint {.importc, header: "ff.h".}
proc f_size(f: ptr FatFile): uint32 {.importc, header: "ff.h".}
proc f_stat(path: cstring; i: ptr FatInfo): cint {.importc, header: "ff.h".}
proc f_opendir(d: ptr FatDir; path: cstring): cint {.importc, header: "ff.h".}
proc f_readdir(d: ptr FatDir; i: ptr FatInfo): cint {.importc, header: "ff.h".}
proc f_closedir(d: ptr FatDir): cint {.importc, header: "ff.h".}
proc f_mkdir(path: cstring): cint {.importc, header: "ff.h".}
proc f_unlink(path: cstring): cint {.importc, header: "ff.h".}
proc filesDiskSettled*() {.importc, cdecl.}
  ## diskio_port.c: the disk is whole again after a change (the kernel may start programs from it)

const
  FaRead = 0x01'u8
  FaWrite = 0x02'u8
  FaCreateAlways = 0x08'u8
  FaOpenAppend = 0x30'u8
  AmFolder = 0x10'u8

var gVolume: FatVolume

proc status(r: cint): FileStatus =
  if r < 0 or r > cint(ord(high(FatResult))): return fsDiskError
  case FatResult(r)
  of frOk: fsOk
  of frNoFile, frNoPath: fsNotFound
  of frInvalidName: fsBadPath
  of frDenied: fsNotEmpty                          # the callers below handle its other meanings (disk or folder full)
  of frExist: fsExists
  of frDiskErr, frIntErr, frNotReady, frInvalidObject, frWriteProtected, frInvalidDrive, frNotEnabled, frNoFilesystem,
     frMkfsAborted, frTimeout, frLocked, frNotEnoughCore, frTooManyOpenFiles, frInvalidParameter: fsDiskError

proc fatMount*(): bool = f_mount(addr gVolume, "", 1) == 0

proc fatStat*(path: cstring; isRoot: bool; kind: var FileKind; size: var uint32): FileStatus =
  if isRoot:                                       # FatFs has no entry for the root folder
    kind = fkFolder; size = 0
    return fsOk
  var i: FatInfo
  result = status(f_stat(path, addr i))
  if result == fsOk:
    kind = if (i.fattrib and AmFolder) != 0: fkFolder else: fkFile
    size = i.fsize

proc fatRead*(path: cstring; at: uint32; buf: pointer; cap: int; count, size: var uint32): FileStatus =
  ## Up to cap bytes from byte `at`. Past the end: 0 bytes, and that is no error.
  var f: FatFile
  result = status(f_open(addr f, path, FaRead))
  if result != fsOk: return
  size = f_size(addr f)
  if at < size:
    result = status(f_lseek(addr f, at))
    var got: cuint
    if result == fsOk: result = status(f_read(addr f, buf, cuint(min(cap, int(size - at))), addr got))
    count = uint32(got)
  let c = status(f_close(addr f))
  if result == fsOk: result = c

proc fatWrite*(path: cstring; append: bool; buf: pointer; len: uint32): FileStatus =
  var f: FatFile
  result = status(f_open(addr f, path, FaWrite or (if append: FaOpenAppend else: FaCreateAlways)))
  if result == fsNotEmpty: return fsNoSpace        # FR_DENIED here: the folder is full or the file is read-only
  if result != fsOk: return
  var done: cuint
  if len > 0: result = status(f_write(addr f, buf, cuint(len), addr done))
  let c = status(f_close(addr f))                  # this is what writes the directory entry
  if result == fsOk: result = c
  if result == fsOk and uint32(done) != len: result = fsNoSpace

proc fatMakeFolder*(path: cstring): FileStatus =
  result = status(f_mkdir(path))
  if result == fsNotEmpty: result = fsNoSpace      # FR_DENIED here: no room for it

proc fatRemove*(path: cstring): FileStatus = status(f_unlink(path))

proc fatList*(path: cstring; first: uint32; buf: ptr UncheckedArray[byte]; cap: int; count, next: var uint32): FileStatus =
  ## Whole entries only, from entry `first`; next = where to go on, 0 when the folder is finished.
  var d: FatDir
  result = status(f_opendir(addr d, path))
  if result != fsOk: return
  var n = 0'u32
  while true:
    var i: FatInfo
    result = status(f_readdir(addr d, addr i))
    if result != fsOk or i.fname[0] == '\0': break
    if n >= first:
      var l = 0
      while l < 255 and i.fname[l] != '\0': inc l
      let kind = if (i.fattrib and AmFolder) != 0: fkFolder else: fkFile
      let wrote = if int(count) < cap: encodeEntry(buf.toOpenArray(int(count), cap - 1), kind, i.fsize, i.fname.toOpenArray(0, l - 1))
                  else: 0
      if wrote == 0:
        next = n
        if count == 0: result = fsBadRequest       # not even one entry fits: going on would never end
        break
      count += uint32(wrote)
    inc n
  discard f_closedir(addr d)                       # only reading: nothing can be lost here
