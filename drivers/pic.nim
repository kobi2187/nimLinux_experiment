# SPDX-License-Identifier: GPL-2.0
## PIC 8259A — Programmable Interrupt Controller
##
## Two cascaded 8259A chips handle hardware IRQs 0-15.
## BIOS maps them to vectors 0x08-0x0F/0x70-0x77 which collide with
## CPU exception vectors. We remap to 0x20-0x2F (safe range).
##
## After picInit(), call picUnmask(irq) then sti() to start receiving IRQs.

import ../arch/x86_64/cpu_primitives

const
  PicMasterCmd*    = 0x20'u16  ## Master PIC command port
  PicMasterData*   = 0x21'u16  ## Master PIC data/mask port
  PicSlaveCmd*     = 0xA0'u16  ## Slave PIC command port
  PicSlaveData*    = 0xA1'u16  ## Slave PIC data/mask port
  PicMasterOffset* = 0x20'u8   ## IRQ  0-7  → vectors 0x20-0x27
  PicSlaveOffset*  = 0x28'u8   ## IRQ  8-15 → vectors 0x28-0x2F
  PicEoi*          = 0x20'u8   ## End-of-interrupt command byte

proc irqToVector*(irq: int): uint8 {.inline.} =
  ## Convert IRQ number (0-15) to remapped interrupt vector.
  if irq < 8: uint8(irq) + PicMasterOffset
  else:       uint8(irq - 8) + PicSlaveOffset

proc picIoWait() {.inline.} =
  ## Short delay after PIC port writes — some hardware needs settling time.
  outb(0x80'u16, 0x00'u8)

proc picInit*() =
  ## Remap both PICs and mask all IRQs.
  ## Call picUnmask(irq) for each IRQ you want to receive.

  # ICW1: begin initialisation sequence, cascade mode, ICW4 required
  outb(PicMasterCmd,  0x11'u8); picIoWait()
  outb(PicSlaveCmd,   0x11'u8); picIoWait()

  # ICW2: vector offsets
  outb(PicMasterData, PicMasterOffset); picIoWait()
  outb(PicSlaveData,  PicSlaveOffset);  picIoWait()

  # ICW3: cascade wiring — master: slave on IR2; slave: cascade id = 2
  outb(PicMasterData, 0x04'u8); picIoWait()
  outb(PicSlaveData,  0x02'u8); picIoWait()

  # ICW4: 8086/88 mode
  outb(PicMasterData, 0x01'u8); picIoWait()
  outb(PicSlaveData,  0x01'u8); picIoWait()

  # Mask all IRQs — caller unmasks what it needs
  outb(PicMasterData, 0xFF'u8)
  outb(PicSlaveData,  0xFF'u8)

proc picEoi*(irq: uint8) {.inline.} =
  ## Send End-Of-Interrupt. Must be called at the END of every IRQ handler.
  if irq >= 8:
    outb(PicSlaveCmd, PicEoi)   # cascade: ack slave first
  outb(PicMasterCmd, PicEoi)

type
  IrqOrigin* = enum
    irqReal          ## a device raised it: run the handlers, then acknowledge as usual
    irqGhostMaster   ## line 7, nothing behind it: the PIC expects NO acknowledgement
    irqGhostSlave    ## line 15, nothing behind it: only the FIRST chip expects one, for its cascade line 2

func irqOrigin*(irq: uint8; inService: uint8): IrqOrigin =
  ## When a line drops again before the CPU has asked which one it was, a PIC answers with its lowest line, 7 or
  ## 15. Such an interrupt is not marked in the chip's own in-service register (`inService`).
  if irq notin [7'u8, 15'u8] or (inService and 0x80'u8) != 0: irqReal
  elif irq == 7: irqGhostMaster
  else: irqGhostSlave

var gGhostIrqs*: uint64       ## how many of those have arrived

proc picCheckGhost*(irq: uint8): bool =
  ## Called first for lines 7 and 15. True: nothing to handle, and acknowledged as it must be. A ghost 15 that is
  ## not acknowledged leaves line 2 in service for good: every device on lines 8..15 is dead until reboot.
  const ReadInService = 0x0B'u8
  let cmd = if irq < 8: PicMasterCmd else: PicSlaveCmd
  outb(cmd, ReadInService)
  case irqOrigin(irq, inb(cmd))
  of irqReal: return false
  of irqGhostMaster: discard
  of irqGhostSlave: outb(PicMasterCmd, PicEoi)
  inc gGhostIrqs
  true

proc picUnmask*(irq: uint8) {.inline.} =
  ## Enable (unmask) a specific IRQ line so it can fire.
  if irq < 8:
    outb(PicMasterData, inb(PicMasterData) and not (1'u8 shl int(irq)))
  else:
    outb(PicSlaveData,  inb(PicSlaveData)  and not (1'u8 shl int(irq - 8)))
    # Slave lines only reach the CPU through the master's cascade input (IRQ2).
    outb(PicMasterData, inb(PicMasterData) and not (1'u8 shl 2))

proc picMask*(irq: uint8) {.inline.} =
  ## Disable (mask) a specific IRQ line.
  if irq < 8:
    outb(PicMasterData, inb(PicMasterData) or (1'u8 shl int(irq)))
  else:
    outb(PicSlaveData,  inb(PicSlaveData)  or (1'u8 shl int(irq - 8)))

const
  PicElcrMaster* = 0x4D0'u16   ## Edge/Level Control: IRQ 0-7  (bit set = level)
  PicElcrSlave*  = 0x4D1'u16   ## Edge/Level Control: IRQ 8-15

proc picSetLevelTriggered*(irq: uint8) =
  ## PCI INTx is level-triggered and shared: in edge mode a line that is still
  ## asserted by a second device after the first is acknowledged never edges
  ## again, and that device's interrupts are lost for good.
  if irq < 8:
    outb(PicElcrMaster, inb(PicElcrMaster) or (1'u8 shl int(irq)))
  else:
    outb(PicElcrSlave,  inb(PicElcrSlave)  or (1'u8 shl int(irq - 8)))
