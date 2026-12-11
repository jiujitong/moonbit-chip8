// CHIP-8 virtual machine core.
//
// Specification: the classic COSMAC VIP behaviour (1977) with configurable
// "quirks", matching the conventions used by the standard test ROM suite.
//
// Determinism: FXNN (random) draws from a seeded LCG instead of host entropy,
// so every run of the same program with the same seed takes the same path —
// this makes the core fully testable.

pub const MEM_SIZE : Int = 4096
pub const PROGRAM_START : Int = 0x200
pub const SCREEN_W : Int = 64
pub const SCREEN_H : Int = 32
pub const STACK_DEPTH : Int = 16
pub const FONT_ADDR : Int = 0x050
pub const FONT_SIZE : Int = 80 // 16 glyphs x 5 bytes

/// Standard 4x5 hex-digit font set (0x0-0xF), loaded at FONT_ADDR.
let font_set : Array[Int] = [
  0xF0, 0x90, 0xF0, 0x90, 0x90, // 0
  0x20, 0x60, 0x20, 0x20, 0x70, // 1
  0xF0, 0x10, 0xF0, 0x80, 0x30, // 2
  0xF0, 0x10, 0xF0, 0x10, 0x80, // 3
  0x90, 0x90, 0xF0, 0x10, 0x10, // 4
  0xF0, 0x80, 0xF0, 0x10, 0xF0, // 5
  0xF0, 0x80, 0xF0, 0x90, 0xF0, // 6
  0xF0, 0x10, 0x20, 0x40, 0x40, // 7
  0xF0, 0x90, 0xF0, 0x90, 0xF0, // 8
  0xF0, 0x90, 0xF0, 0x10, 0xF0, // 9
  0xF0, 0x90, 0xF0, 0x90, 0x90, // A
  0xE0, 0x90, 0xE0, 0x90, 0xE0, // B
  0xF0, 0x80, 0x80, 0x80, 0xF0, // C
  0xE0, 0x90, 0x90, 0x90, 0xE0, // D
  0xF0, 0x80, 0xF0, 0x80, 0xF0, // E
  0xF0, 0x80, 0xF0, 0x80, 0x80, // F
]

/// Behaviour switches for the historically ambiguous opcodes.
/// Defaults follow the original COSMAC VIP; flip individual fields for
/// the newer chip-8 / SUPER-CHIP conventions.
pub(all) struct Quirks {
  shifting_uses_vy : Bool   // 8XY6/8XYE: true = shift Vy into Vx (chip-48), false = shift Vx (original)
  jumping_uses_vx : Bool    // BxNN: true = jump to NN + Vx (SUPER-CHIP), false = NNN + V0 (original)
  memory_increment : Bool   // FX55/FX65: true = I += X + 1 after the move (chip-48), false = I unchanged (original)
  vf_reset_on_logic : Bool  // 8XY1/2/3: true = clear VF after logical ops (modern), false = keep VF (original)
}

pub fn original_quirks() -> Quirks {
  { shifting_uses_vy: false, jumping_uses_vx: false, memory_increment: false, vf_reset_on_logic: false }
}

/// The machine state. All fields are public for tests and frontends.
pub(all) struct Machine {
  mem : Array[Int]          // MEM_SIZE bytes (Int holding 0..255)
  v : Array[Int]            // 16 data registers V0..VF
  mut i_reg : Int           // address register I
  mut pc : Int              // program counter
  stack : Array[Int]        // STACK_DEPTH entries
  mut sp : Int              // stack fill level
  mut dt : Int              // delay timer
  mut st : Int              // sound timer
  display : Array[Bool]     // SCREEN_W * SCREEN_H pixels, row-major
  keys : Array[Bool]        // 16 keys, true = pressed
  mut wait_reg : Int        // FX0A: register index waiting for a key; -1 = not waiting
  quirks : Quirks
  mut seed : Int            // LCG state for FXNN
}

/// Create a fresh machine: font loaded at FONT_ADDR, PC = PROGRAM_START.
pub fn Machine::new(seed : Int) -> Machine {
  let m : Machine = {
    mem: Array::make(MEM_SIZE, 0),
    v: Array::make(16, 0),
    i_reg: 0,
    pc: PROGRAM_START,
    stack: Array::make(STACK_DEPTH, 0),
    sp: 0,
    dt: 0,
    st: 0,
    display: Array::make(SCREEN_W * SCREEN_H, false),
    keys: Array::make(16, false),
    wait_reg: -1,
    quirks: original_quirks(),
    seed: seed & 0x7FFFFFFF,
  }
  for k in 0..<FONT_SIZE {
    m.mem[FONT_ADDR + k] = font_set[k] & 0xFF
  }
  m
}

/// Load a ROM into memory at PROGRAM_START.
pub fn Machine::load_rom(self : Machine, rom : Array[Int]) -> Unit {
  for k in 0..<rom.length() {
    self.mem[PROGRAM_START + k] = rom[k] & 0xFF
  }
}

/// Deterministic pseudo-random byte for FXNN (16-bit LCG).
fn Machine::next_random(self : Machine) -> Int {
  self.seed = (self.seed * 1103515245 + 12345) & 0x7FFFFFFF
  (self.seed >> 16) & 0xFF
}

/// Read one display pixel.
pub fn Machine::pixel(self : Machine, x : Int, y : Int) -> Bool {
  self.display[(y % SCREEN_H) * SCREEN_W + (x % SCREEN_W)]
}

/// Press or release a key.
pub fn Machine::set_key(self : Machine, key : Int, down : Bool) -> Unit {
  if key >= 0 && key < 16 {
    self.keys[key] = down
  }
}

/// Count of currently pressed keys, or -1 sentinel handling stays internal.
fn Machine::first_pressed_key(self : Machine) -> Int {
  for k in 0..<16 {
    if self.keys[k] {
      return k
    }
  }
  -1
}

/// Decrement delay and sound timers; call at 60 Hz.
pub fn Machine::tick_timers(self : Machine) -> Unit {
  if self.dt > 0 {
    self.dt = self.dt - 1
  }
  if self.st > 0 {
    self.st = self.st - 1
  }
}

/// Sound is on while the sound timer is non-zero.
pub fn Machine::sound_on(self : Machine) -> Bool {
  self.st > 0
}

/// Fetch the 16-bit big-endian opcode at PC without executing it.
fn Machine::fetch(self : Machine) -> Int raise Failure {
  if self.pc < 0 || self.pc + 1 >= MEM_SIZE {
    raise Failure::Failure("PC out of memory: " + self.pc.to_string())
  }
  (self.mem[self.pc] << 8) | self.mem[self.pc + 1]
}

/// Execute one full instruction cycle: fetch, decode, execute.
/// Raises Failure on an unknown opcode or stack underflow/overflow.
pub fn Machine::step(self : Machine) -> Unit raise Failure {
  // FX0A hold: if a register is waiting for a key, keep PC pointing at the
  // FX0A instruction and poll every cycle.
  if self.wait_reg >= 0 {
    let k = self.first_pressed_key()
    if k < 0 {
      return
    }
    self.v[self.wait_reg] = k
    self.wait_reg = -1
  }
  let opcode = self.fetch()
  self.pc = self.pc + 2
  let x = (opcode >> 8) & 0x0F
  let y = (opcode >> 4) & 0x0F
  let n = opcode & 0x0F
  let nn = opcode & 0xFF
  let nnn = opcode & 0x0FFF
  match opcode >> 12 {
    0 =>
      if opcode == 0x00E0 {
        // CLS
        for k in 0..<(SCREEN_W * SCREEN_H) {
          self.display[k] = false
        }
      } else if opcode == 0x00EE {
        // RET
        if self.sp == 0 {
          raise Failure::Failure("stack underflow at RET")
        }
        self.sp = self.sp - 1
        self.pc = self.stack[self.sp]
      } else {
        // 0NNN (machine code call) is intentionally treated as a no-op;
        // real ROMs for the interpreters we target never use it.
      }
    1 => self.pc = nnn                              // 1NNN JP
    2 => {                                          // 2NNN CALL
      if self.sp >= STACK_DEPTH {
        raise Failure::Failure("stack overflow at CALL")
      }
      self.stack[self.sp] = self.pc
      self.sp = self.sp + 1
      self.pc = nnn
    }
    3 =>                                            // 3XNN SE Vx, nn
      if self.v[x] == nn {
        self.pc = self.pc + 2
      }
    4 =>                                            // 4XNN SNE Vx, nn
      if self.v[x] != nn {
        self.pc = self.pc + 2
      }
    5 =>                                            // 5XY0 SE Vx, Vy
      if n == 0 && self.v[x] == self.v[y] {
        self.pc = self.pc + 2
      } else if n != 0 {
        raise Failure::Failure("unknown opcode 0x" + opcode.to_string())
      }
    6 => self.v[x] = nn                             // 6XNN LD Vx, nn
    7 => self.v[x] = (self.v[x] + nn) & 0xFF        // 7XNN ADD Vx, nn (VF untouched)
    8 =>                                            // 8XY* arithmetic/logic
      if n == 0 {
        self.v[x] = self.v[y]
      } else if n == 1 {
        self.v[x] = (self.v[x] | self.v[y]) & 0xFF
        if self.quirks.vf_reset_on_logic {
          self.v[0xF] = 0
        }
      } else if n == 2 {
        self.v[x] = (self.v[x] & self.v[y]) & 0xFF
        if self.quirks.vf_reset_on_logic {
          self.v[0xF] = 0
        }
      } else if n == 3 {
        self.v[x] = (self.v[x] ^ self.v[y]) & 0xFF
        if self.quirks.vf_reset_on_logic {
          self.v[0xF] = 0
        }
      } else if n == 4 {
        let sum = self.v[x] + self.v[y]
        self.v[x] = sum & 0xFF
        self.v[0xF] = if sum > 0xFF { 1 } else { 0 }
      } else if n == 5 {
        let diff = self.v[x] - self.v[y]
        self.v[0xF] = if self.v[x] >= self.v[y] { 1 } else { 0 }
        self.v[x] = diff & 0xFF
      } else if n == 6 {
        let src = if self.quirks.shifting_uses_vy { self.v[y] } else { self.v[x] }
        self.v[0xF] = src & 0x01
        self.v[x] = (src >> 1) & 0xFF
      } else if n == 7 {
        let diff = self.v[y] - self.v[x]
        self.v[0xF] = if self.v[y] >= self.v[x] { 1 } else { 0 }
        self.v[x] = diff & 0xFF
      } else if n == 0xE {
        let src = if self.quirks.shifting_uses_vy { self.v[y] } else { self.v[x] }
        self.v[0xF] = (src >> 7) & 0x01
        self.v[x] = (src << 1) & 0xFF
      } else {
        raise Failure::Failure("unknown opcode 0x" + opcode.to_string())
      }
    9 =>                                            // 9XY0 SNE Vx, Vy
      if n == 0 && self.v[x] != self.v[y] {
        self.pc = self.pc + 2
      } else if n != 0 {
        raise Failure::Failure("unknown opcode 0x" + opcode.to_string())
      }
    0xA => self.i_reg = nnn                         // ANNN LD I, nnn
    0xB => self.pc = nnn + (if self.quirks.jumping_uses_vx { self.v[x] } else { self.v[0] }) // BxNN JP
    0xC => self.v[x] = self.next_random() & nn      // CXNN RND
    0xD => self.draw_sprite(x, y, n)                // DXYN DRW
    0xE =>
      if nn == 0x9E {
        // EX9E SE Vx, key (skip if pressed)
        if self.v[x] < 16 && self.keys[self.v[x]] {
          self.pc = self.pc + 2
        }
      } else if nn == 0xA1 {
        // EXA1 SNE Vx, key (skip if not pressed)
        if self.v[x] < 16 && !self.keys[self.v[x]] {
          self.pc = self.pc + 2
        }
      } else {
        raise Failure::Failure("unknown opcode 0x" + opcode.to_string())
      }
    0xF =>
      match nn {
        0x07 => self.v[x] = self.dt                 // FX07 LD Vx, DT
        0x0A => {                                   // FX0A LD Vx, K (wait)
          let k = self.first_pressed_key()
          if k < 0 {
            self.wait_reg = x
            self.pc = self.pc - 2 // re-execute this FX0A until a key lands
          } else {
            self.v[x] = k
          }
        }
        0x15 => self.dt = self.v[x]                 // FX15 LD DT, Vx
        0x18 => self.st = self.v[x]                 // FX18 LD ST, Vx
        0x1E => self.i_reg = (self.i_reg + self.v[x]) & 0xFFFF // FX1E ADD I, Vx
        0x29 => self.i_reg = FONT_ADDR + (self.v[x] & 0x0F) * 5 // FX29 LD F, Vx
        0x33 => {                                   // FX33 LD B, Vx (BCD)
          let val = self.v[x]
          self.mem[self.i_reg] = (val / 100) % 10
          self.mem[self.i_reg + 1] = (val / 10) % 10
          self.mem[self.i_reg + 2] = val % 10
        }
        0x55 => {                                   // FX55 LD [I], Vx
          for k in 0..=x {
            self.mem[self.i_reg + k] = self.v[k]
          }
          if self.quirks.memory_increment {
            self.i_reg = self.i_reg + x + 1
          }
        }
        0x65 => {                                   // FX65 LD Vx, [I]
          for k in 0..=x {
            self.v[k] = self.mem[self.i_reg + k]
          }
          if self.quirks.memory_increment {
            self.i_reg = self.i_reg + x + 1
          }
        }
        _ => raise Failure::Failure("unknown opcode 0x" + opcode.to_string())
      }
    _ => raise Failure::Failure("unknown opcode 0x" + opcode.to_string())
  }
}

/// DXYN: draw an N-row sprite at (Vx, Vy), XOR with the screen, VF = collision.
/// Coordinates wrap; sprite bytes live at mem[I..I+N].
fn Machine::draw_sprite(self : Machine, x : Int, y : Int, rows : Int) -> Unit {
  self.v[0xF] = 0
  let px = self.v[x] % SCREEN_W
  let py = self.v[y] % SCREEN_H
  for row in 0..<rows {
    let byte = self.mem[self.i_reg + row] & 0xFF
    let py2 = (py + row) % SCREEN_H
    for col in 0..<8 {
      if ((byte >> (7 - col)) & 0x01) == 1 {
        let px2 = (px + col) % SCREEN_W
        let idx = py2 * SCREEN_W + px2
        if self.display[idx] {
          // pixel was set: XOR turns it off and flags the collision
          self.display[idx] = false
          self.v[0xF] = 1
        } else {
          self.display[idx] = true
        }
      }
    }
  }
}

/// Render the display into a text preview ('#' / '.'), mainly for tests
/// and the README.
pub fn Machine::display_text(self : Machine) -> String {
  let sb = StringBuilder::new()
  for row in 0..<SCREEN_H {
    for col in 0..<SCREEN_W {
      sb.write_char(if self.display[row * SCREEN_W + col] { '#' } else { '.' })
    }
    sb.write_char('\n')
  }
  sb.to_string()
}

// ---- inline tests for the mutable-state paths (stack + display) ----

test "inline: stack overflow raises" {
  let m : Machine = Machine::new(0x1234)
  m.load_rom([0x22, 0x00]) // CALL 0x200 = call self forever
  let mut steps = 0
  try {
    while steps < 200 {
      m.step()
      steps = steps + 1
    }
  } catch {
    _ => ()
  }
  assert_true(steps < 200)
}

test "inline: DXYN x wraps at screen edge" {
  let m : Machine = Machine::new(0x1234)
  m.load_rom([0xA3, 0x00, 0x60, 63, 0x61, 0x00, 0xD0, 0x11])
  m.mem[0x300] = 0xC3
  m.step()
  m.step()
  m.step()
  m.step()
  assert_true(m.pixel(63, 0))
  assert_true(m.pixel(0, 0))
  assert_true(m.pixel(5, 0))
  assert_true(m.pixel(6, 0))
}
