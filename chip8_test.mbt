// Chip-8 core tests: every opcode's semantics is asserted against the
// COSMAC VIP behaviour (original quirks). Helpers build machines with
// inline ROMs so each test pins a single behaviour.

fn mk(rom : Array[Int]) -> Machine raise Failure {
  let m = Machine::new(0x1234)
  m.load_rom(rom)
  m
}

fn vx(m : Machine, x : Int) -> Int {
  m.v[x]
}

// ---- program flow ----

test "6XNN loads immediate and 1NNN jumps" {
  let m = mk([0x61, 0x2A, 0x11, 0x00])
  m.step() // V1 = 0x2A
  assert_eq(vx(m, 1), 0x2A)
  assert_eq(m.pc, 0x202)
  m.step() // 1NNN jump to 0x100
  assert_eq(m.pc, 0x100)
}

test "2NNN call pushes and 00EE returns" {
  let m = mk([0x22, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xEE])
  m.step() // call 0x208
  assert_eq(m.pc, 0x208)
  assert_eq(m.sp, 1)
  m.step() // opcode at 0x208 = 0x00EE -> return to 0x202
  assert_eq(m.pc, 0x202)
  assert_eq(m.sp, 0)
}

test "stack overflow raises" {
  let m = mk([0x22, 0x00]) // CALL 0x200 = call self forever
  let mut steps = 0
  try {
    while steps < 200 {
      m.step()
      steps = steps + 1
    }
  } catch {
    _ => () // raised: loop stops early
  }
  // stack depth is 16; if the overflow were never raised the loop would
  // run the full 200 iterations
  assert_true(steps < 200)
}

// ---- skips ----

test "3XNN skips when equal" {
  let m = mk([0x60, 0x05, 0x30, 0x05, 0x11, 0x00])
  m.step() // V0 = 5
  m.step() // 3XNN: V0 == 5 -> skip the jump
  assert_eq(m.pc, 0x206)
}

test "4XNN skips when not equal" {
  let m = mk([0x60, 0x05, 0x40, 0x06, 0x11, 0x00])
  m.step() // V0 = 5
  m.step() // 4XNN: V0 != 6 -> skip
  assert_eq(m.pc, 0x206)
}

test "9XY0 skips when not equal, 5XY0 skips when equal" {
  let m = mk([0x60, 0x01, 0x61, 0x02, 0x90, 0x10, 0x50, 0x10])
  m.step() // V0 = 1
  m.step() // V1 = 2
  m.step() // 9XY0: 1 != 2 -> skip
  assert_eq(m.pc, 0x208)
  m.step() // 5XY0: 1 != 2 -> no skip
  assert_eq(m.pc, 0x20A)
}

test "5XY0 skips when equal, 9XY0 does not" {
  let m = mk([0x60, 0x03, 0x61, 0x03, 0x50, 0x10, 0x91, 0x00])
  m.step() // V0 = 3
  m.step() // V1 = 3
  m.step() // 5XY0: equal -> skip (lands on 0x9100)
  assert_eq(m.pc, 0x208)
  m.step() // 9XY0: equal -> no skip
  assert_eq(m.pc, 0x20A)
}

// ---- arithmetic ----

test "7XNN wraps without touching VF" {
  let m = mk([0x60, 0xFF, 0x70, 0x02])
  m.v[0xF] = 1
  m.step() // V0 = 0xFF
  m.step() // 0x7002: V0 += 2 -> 0x01, VF untouched
  assert_eq(vx(m, 0), 0x01)
  assert_eq(vx(m, 0xF), 1)
}

test "8XY4 add with carry" {
  let m = mk([0x60, 0xF0, 0x61, 0x20, 0x80, 0x14])
  m.step() // V0 = 0xF0
  m.step() // V1 = 0x20
  m.step() // V0 += V1 = 0x110 -> V0 = 0x10, VF = 1
  assert_eq(vx(m, 0), 0x10)
  assert_eq(vx(m, 0xF), 1)
}

test "8XY5 subtract with borrow" {
  let m = mk([0x60, 0x10, 0x61, 0x20, 0x80, 0x15])
  m.step() // V0 = 0x10
  m.step() // V1 = 0x20
  m.step() // V0 -= V1: borrow -> V0 = 0xF0, VF = 0
  assert_eq(vx(m, 0), 0xF0)
  assert_eq(vx(m, 0xF), 0)
  let m2 = mk([0x61, 0x20, 0x60, 0x10, 0x81, 0x05])
  m2.step() // V1 = 0x20
  m2.step() // V0 = 0x10
  m2.step() // V1 -= V0: no borrow -> V1 = 0x10, VF = 1
  assert_eq(vx(m2, 1), 0x10)
  assert_eq(vx(m2, 0xF), 1)
}

test "8XY7 subtract reverse" {
  let m = mk([0x60, 0x10, 0x61, 0x30, 0x80, 0x17])
  m.step() // V0 = 0x10
  m.step() // V1 = 0x30
  m.step() // V0 = V1 - V0 = 0x20, VF = 1
  assert_eq(vx(m, 0), 0x20)
  assert_eq(vx(m, 0xF), 1)
}

test "8XY6 shifts right using Vx (original quirk)" {
  let m = mk([0x60, 0x05, 0x80, 0x06])
  m.step() // V0 = 5 (0b101)
  m.step() // V0 >>= 1 -> 0x02, VF = LSB = 1
  assert_eq(vx(m, 0), 0x02)
  assert_eq(vx(m, 0xF), 1)
}

test "8XYE shifts left with carry" {
  let m = mk([0x60, 0x80, 0x80, 0x0E])
  m.step() // V0 = 0x80
  m.step() // V0 <<= 1 -> 0x00, VF = MSB = 1
  assert_eq(vx(m, 0), 0x00)
  assert_eq(vx(m, 0xF), 1)
}

test "8XY1 2 3 logic ops (original keeps VF)" {
  let m = mk([0x60, 0xF0, 0x61, 0x0F, 0x80, 0x11])
  m.v[0xF] = 5
  m.step() // V0 = 0xF0
  m.step() // V1 = 0x0F
  m.step() // 0x8011 OR: V0 = 0xFF; original quirk keeps VF
  assert_eq(vx(m, 0), 0xFF)
  assert_eq(vx(m, 0xF), 5)
  let m2 = mk([0x60, 0xF0, 0x61, 0x0F, 0x80, 0x12])
  m2.step()
  m2.step()
  m2.step() // 0x8012 AND: V0 = 0
  assert_eq(vx(m2, 0), 0x00)
  let m3 = mk([0x60, 0xF0, 0x61, 0x0F, 0x80, 0x13])
  m3.step()
  m3.step()
  m3.step() // 0x8013 XOR: V0 = 0xFF
  assert_eq(vx(m3, 0), 0xFF)
}

// ---- registers and memory ----

test "ANNN sets I, FX1E adds" {
  let m = mk([0xA1, 0x00, 0x60, 0x10, 0xF0, 0x1E])
  m.step() // I = 0x100
  m.step() // V0 = 0x10
  m.step() // I += V0
  assert_eq(m.i_reg, 0x110)
}

test "FX33 BCD conversion" {
  let m = mk([0xA2, 0x00, 0x60, 0xE7, 0xF0, 0x33])
  // I = 0x200 (rom start), V0 = 0xE7 = 231 -> digits 2,3,1
  m.step()
  m.step()
  m.step()
  assert_eq(m.mem[0x200], 2)
  assert_eq(m.mem[0x201], 3)
  assert_eq(m.mem[0x202], 1)
}

test "FX55 FX65 original quirk keeps I" {
  let m = mk([0x60, 0x11, 0x61, 0x22, 0xA3, 0x00, 0xF1, 0x55, 0xF1, 0x65])
  m.step() // V0 = 0x11
  m.step() // V1 = 0x22
  m.step() // I = 0x300
  m.step() // FX55 (x=1): store V0..V1 at 0x300..0x301, I unchanged
  m.step() // FX65 (x=1): load V0..V1 back
  assert_eq(m.i_reg, 0x300)
  assert_eq(vx(m, 0), 0x11)
  assert_eq(vx(m, 1), 0x22)
}

test "FX29 points I at digit font" {
  let m = mk([0x60, 0x0C, 0xF0, 0x29])
  m.step() // V0 = 12 ('C')
  m.step()
  assert_eq(m.i_reg, 0x050 + 12 * 5)
  assert_eq(m.mem[m.i_reg], 0xF0) // glyph C = F0 80 80 80 F0
  assert_eq(m.mem[m.i_reg + 1], 0x80)
}

// ---- timers and keys ----

test "timers tick down to zero" {
  let m = mk([0x60, 0x03, 0xF0, 0x15, 0xF0, 0x18])
  m.step() // V0 = 3
  m.step() // DT = 3
  m.step() // ST = 3
  assert_true(m.sound_on())
  m.tick_timers()
  m.tick_timers()
  m.tick_timers()
  m.tick_timers() // extra tick must clamp at zero
  assert_eq(m.dt, 0)
  assert_eq(m.st, 0)
  assert_false(m.sound_on())
}

test "FX0A waits for key then stores index" {
  let m = mk([0xF0, 0x0A, 0x60, 0x00])
  m.step() // FX0A with no key pressed: PC stays at 0x200
  assert_eq(m.pc, 0x200)
  m.set_key(7, true)
  m.step() // key 7 lands
  assert_eq(vx(m, 0), 7)
  assert_eq(m.pc, 0x202)
  m.step() // 0x6000 no-op continues
  assert_eq(m.pc, 0x204)
}

test "EX9E skips when key pressed" {
  let m = mk([0x60, 0x05, 0xE0, 0x9E, 0x11, 0x00])
  m.set_key(5, true)
  m.step() // V0 = 5
  m.step() // EX9E: key 5 pressed -> skip
  assert_eq(m.pc, 0x206)
}

test "EXA1 skips when key released" {
  let m = mk([0x60, 0x05, 0xE0, 0xA1, 0x11, 0x00])
  m.set_key(5, false)
  m.step() // V0 = 5
  m.step() // EXA1: key 5 released -> skip
  assert_eq(m.pc, 0x206)
  let m2 = mk([0x60, 0x05, 0xE0, 0xA1, 0x11, 0x00])
  m2.set_key(5, true)
  m2.step() // V0 = 5
  m2.step() // EXA1: key 5 pressed -> no skip
  assert_eq(m2.pc, 0x204)
}

// ---- drawing ----

test "DXYN draw xor collision and wrap" {
  let m = mk([0xA3, 0x00, 0x60, 0x00, 0x61, 0x00, 0xD0, 0x01, 0xD0, 0x01])
  m.mem[0x300] = 0x80 // one pixel at bit 7
  m.step() // I = 0x300
  m.step() // V0 = 0
  m.step() // V1 = 0
  m.step() // draw -> pixel(0,0) set, VF = 0
  assert_true(m.pixel(0, 0))
  assert_eq(vx(m, 0xF), 0)
  m.step() // draw again same place -> XOR off, VF = 1
  assert_false(m.pixel(0, 0))
  assert_eq(vx(m, 0xF), 1)
}

test "DXYN x wraps at screen edge" {
  let m = mk([0xA3, 0x00, 0x60, 63, 0x61, 0x00, 0xD0, 0x11])
  m.mem[0x300] = 0xC3 // bits at offsets 0,1,6,7
  m.step() // I = 0x300
  m.step() // V0 = 63
  m.step() // V1 = 0
  m.step() // D101: draw at (V0=63, V1=0): lit pixels 63, 0, 5, 6 after wrap
  assert_true(m.pixel(63, 0))
  assert_true(m.pixel(0, 0))
  assert_true(m.pixel(5, 0))
  assert_true(m.pixel(6, 0))
  assert_false(m.pixel(1, 0))
  assert_false(m.pixel(3, 0))
}

// ---- font and misc ----

test "font glyph layout" {
  let m = Machine::new(1)
  // digit 1 glyph at FONT_ADDR + 5: 0x20 0x60 0x20 0x20 0x70
  assert_eq(m.mem[0x050 + 5], 0x20)
  assert_eq(m.mem[0x050 + 6], 0x60)
  assert_eq(m.mem[0x050 + 9], 0x70)
}

test "display_text dimensions" {
  let m = Machine::new(1)
  let lines = m.display_text().split("\n").collect()
  assert_eq(lines.length(), 33) // 32 rows + trailing empty piece
  assert_eq(lines[0].length(), 64)
}

test "deterministic RNG: same seed same path" {
  let m1 = mk([0xC0, 0xFF, 0xC1, 0x42])
  let m2 = mk([0xC0, 0xFF, 0xC1, 0x42])
  m1.step()
  m1.step()
  m2.step()
  m2.step()
  assert_eq(vx(m1, 0), vx(m2, 0))
  assert_eq(vx(m1, 1), vx(m2, 1))
  assert_true(vx(m1, 0) >= 0 && vx(m1, 0) <= 255)
}
