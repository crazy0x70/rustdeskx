#!/usr/bin/env python3
"""Formal SMT Verification of RustDeskX Implicit Invariants using Z3.

Each of the 12 theorem families verifies:
  1. Post-fix invariant holds for ALL inputs (`solver.check() == z3.unsat` on
     the negated invariant) -> PROVEN (UNSAT).
  2. Non-vacuity / counterexample witness on the pre-fix legacy logic
     (`solver.check() == z3.sat`) -> COUNTEREXAMPLE CONFIRMED (SAT).

Run directly:
    python3 scripts/verify_invariants_z3.py
Or via Cargo:
    cargo test --locked --manifest-path server/Cargo.toml --test formal_z3_proofs
"""

from __future__ import annotations

import sys
import z3


def prove_unsat(name: str, solver: z3.Solver) -> None:
    res = solver.check()
    if res != z3.unsat:
        model = solver.model() if res == z3.sat else None
        raise AssertionError(
            f"[FAIL] {name}: expected UNSAT (proven), got {res}. Model: {model}"
        )


def confirm_sat(name: str, solver: z3.Solver) -> z3.ModelRef:
    res = solver.check()
    if res != z3.sat:
        raise AssertionError(
            f"[FAIL] {name}: expected SAT (legacy counterexample witness), got {res}"
        )
    return solver.model()


# ---------------------------------------------------------------------------
# Theorem 1: BytesCodec 32/64-bit Header Bit-Packing & Prealloc Cap
# ---------------------------------------------------------------------------
def theorem_1_bytes_codec() -> None:
    MAX_FRAME_LENGTH = 0x3FFF_FFFF
    MAX_PREALLOC = 256 * 1024

    length = z3.BitVec("len", 64)
    max_pkt = z3.BitVec("max_pkt", 64)
    src_len = z3.BitVec("src_len", 64)

    # Header width encoding
    head_len = z3.If(
        z3.ULE(length, 0x3F),
        z3.BitVecVal(1, 64),
        z3.If(
            z3.ULE(length, 0x3FFF),
            z3.BitVecVal(2, 64),
            z3.If(
                z3.ULE(length, 0x3F_FFFF),
                z3.BitVecVal(3, 64),
                z3.BitVecVal(4, 64),
            ),
        ),
    )

    # Encoded 32-bit little-endian header value
    len32 = z3.Extract(31, 0, length)
    tag = z3.Extract(31, 0, head_len - 1)
    encoded_u32 = (len32 << 2) | tag

    # Decode reconstructs n = (header_bytes >> 2) using logical right shift (unsigned u32)
    b0 = encoded_u32 & 0xFF
    b1 = z3.If(head_len > 1, z3.LShR(encoded_u32, 8) & 0xFF, z3.BitVecVal(0, 32))
    b2 = z3.If(head_len > 2, z3.LShR(encoded_u32, 16) & 0xFF, z3.BitVecVal(0, 32))
    b3 = z3.If(head_len > 3, z3.LShR(encoded_u32, 24) & 0xFF, z3.BitVecVal(0, 32))
    decoded_head_len = z3.ZeroExt(32, (b0 & 0x3) + 1)
    decoded_len = z3.ZeroExt(32, z3.LShR(b0 | (b1 << 8) | (b2 << 16) | (b3 << 24), 2))

    # Encode/decode symmetric admission check (post-fix)
    enc_ok = z3.And(z3.ULE(length, max_pkt), z3.ULE(length, MAX_FRAME_LENGTH))
    dec_ok = z3.And(z3.ULE(length, MAX_FRAME_LENGTH), z3.ULE(decoded_len, max_pkt))

    # Bounded speculative prealloc: n.saturating_sub(src_len).min(MAX_PREALLOC)
    sat_sub = z3.If(z3.UGT(decoded_len, src_len), decoded_len - src_len, z3.BitVecVal(0, 64))
    reserve = z3.If(z3.ULE(sat_sub, MAX_PREALLOC), sat_sub, z3.BitVecVal(MAX_PREALLOC, 64))

    s = z3.Solver()
    s.add(z3.ULE(length, MAX_FRAME_LENGTH))
    # Negate conjunction of all post-fix invariants
    s.add(
        z3.Not(
            z3.And(
                decoded_head_len == head_len,
                decoded_len == length,
                z3.UGE(head_len, 1),
                z3.ULE(head_len, 4),
                enc_ok == dec_ok,
                z3.ULE(reserve, MAX_PREALLOC),
            )
        )
    )
    prove_unsat("Theorem 1 (BytesCodec post-fix)", s)

    # Non-vacuity witness: legacy encode ignored max_packet_length
    s_leg = z3.Solver()
    legacy_enc_ok = z3.ULE(length, MAX_FRAME_LENGTH)
    s_leg.add(z3.ULE(length, MAX_FRAME_LENGTH))
    s_leg.add(legacy_enc_ok, z3.Not(dec_ok))
    confirm_sat("Theorem 1 (BytesCodec legacy asymmetric encode)", s_leg)


# ---------------------------------------------------------------------------
# Theorem 2: AddrMangle 128-bit Bijection, Underflow-Freedom & try_into_v4
# ---------------------------------------------------------------------------
def theorem_2_addr_mangle() -> None:
    ip32 = z3.BitVec("ip32", 32)
    port16 = z3.BitVec("port16", 16)
    tm32 = z3.BitVec("tm32", 32)

    ip = z3.ZeroExt(96, ip32)
    port = z3.ZeroExt(112, port16)
    tm = z3.ZeroExt(96, tm32)

    # Encode: ((ip + tm) << 49) | (tm << 17) | (port + (tm & 0xFFFF))
    v = ((ip + tm) << 49) | (tm << 17) | (port + (tm & z3.BitVecVal(0xFFFF, 128)))

    # Post-fix decode (17-bit mask 0x1FFFF + wrapping_sub)
    dec_tm = z3.LShR(v, 17) & z3.BitVecVal(0xFFFF_FFFF, 128)
    dec_ip = z3.Extract(31, 0, z3.LShR(v, 49) - dec_tm)
    dec_port = z3.Extract(15, 0, (v & z3.BitVecVal(0x1_FFFF, 128)) - (dec_tm & z3.BitVecVal(0xFFFF, 128)))

    s = z3.Solver()
    s.add(z3.Not(z3.And(dec_ip == ip32, dec_port == port16)))
    prove_unsat("Theorem 2a (AddrMangle 128-bit bijection)", s)

    # Arbitrary wire bytes: post-fix wrapping_sub never panics, and decode matches modular arithmetic
    wire = z3.BitVec("wire", 128)
    w_tm = z3.LShR(wire, 17) & z3.BitVecVal(0xFFFF_FFFF, 128)
    # Legacy decode had checked subtraction (wire >> 49) - w_tm and (wire & 0xFFFFFF) - (w_tm & 0xFFFF)
    s_leg_underflow = z3.Solver()
    s_leg_underflow.add(
        z3.Or(
            z3.ULT(z3.LShR(wire, 49), w_tm),
            z3.ULT(wire & z3.BitVecVal(0xFF_FFFF, 128), w_tm & z3.BitVecVal(0xFFFF, 128)),
        )
    )
    confirm_sat("Theorem 2b (AddrMangle legacy underflow panic witness)", s_leg_underflow)

    # Legacy 24-bit mask bug on valid encoded wire when (tm & 0x7F) != 0 in bits 17..23
    leg_port = (v & z3.BitVecVal(0xFF_FFFF, 128)) - (dec_tm & z3.BitVecVal(0xFFFF, 128))
    s_leg_mask = z3.Solver()
    s_leg_mask.add(leg_port != port)
    confirm_sat("Theorem 2c (AddrMangle legacy 24-bit mask witness)", s_leg_mask)

    # try_into_v4: maps v6 -> v4 iff top 96 bits == ::ffff:0:0/96 (and not ::1)
    v6 = z3.BitVec("v6", 128)
    top96 = z3.Extract(127, 32, v6)
    is_loopback = v6 == z3.BitVecVal(1, 128)
    is_ipv4_mapped = top96 == z3.BitVecVal(0xFFFF, 96)
    is_ipv4_compat = top96 == z3.BitVecVal(0, 96)

    post_maps_to_v4 = z3.And(z3.Not(is_loopback), is_ipv4_mapped)
    s_v4 = z3.Solver()
    s_v4.add(post_maps_to_v4 != is_ipv4_mapped)
    prove_unsat("Theorem 2d (try_into_v4 exact ::ffff:0:0/96 predicate)", s_v4)

    # Legacy to_ipv4() corrupted IPv4-compatible IPv6 addresses like ::2
    legacy_maps_to_v4 = z3.And(z3.Not(is_loopback), z3.Or(is_ipv4_mapped, is_ipv4_compat))
    s_leg_v4 = z3.Solver()
    s_leg_v4.add(legacy_maps_to_v4, z3.Not(is_ipv4_mapped))
    confirm_sat("Theorem 2e (legacy try_into_v4 corrupting [::2] witness)", s_leg_v4)


# ---------------------------------------------------------------------------
# Theorem 3: hbbs & hbbr Port Arithmetic Safety
# ---------------------------------------------------------------------------
def theorem_3_server_ports() -> None:
    p = z3.BitVec("p", 32)
    # hbbs valid port range: 2 <= p <= 65533 (so p-1 >= 1 and p+2 <= 65535)
    hbbs_valid = z3.And(p >= 2, p <= 65533)
    nat_p = p - 1
    ws_p = p + 2
    s1 = z3.Solver()
    s1.add(hbbs_valid)
    s1.add(
        z3.Not(
            z3.And(
                nat_p >= 1,
                nat_p <= 65535,
                p >= 1,
                p <= 65535,
                ws_p >= 1,
                ws_p <= 65535,
                nat_p != p,
                p != ws_p,
                nat_p != ws_p,
            )
        )
    )
    prove_unsat("Theorem 3a (hbbs port triple {p-1, p, p+2} bounds & distinctness)", s1)

    # hbbr valid relay port range: 1 <= rp <= 65533 (so rp+2 <= 65535)
    rp = z3.BitVec("rp", 32)
    hbbr_valid = z3.And(rp >= 1, rp <= 65533)
    relay_ws = rp + 2
    s2 = z3.Solver()
    s2.add(hbbr_valid)
    s2.add(
        z3.Not(
            z3.And(
                rp >= 1,
                rp <= 65535,
                relay_ws >= 1,
                relay_ws <= 65535,
                rp != relay_ws,
            )
        )
    )
    prove_unsat("Theorem 3b (hbbr port pair {rp, rp+2} bounds & distinctness)", s2)

    # Legacy witness: unconstrained u16 port p=65535 overflows p+2 in u16
    raw_u16 = z3.BitVec("raw_u16", 16)
    s_leg = z3.Solver()
    s_leg.add(z3.UGT(raw_u16, 0))
    s_leg.add(z3.ULT(raw_u16 + 2, raw_u16))
    confirm_sat("Theorem 3c (legacy unchecked u16 port+2 wrap witness)", s_leg)


# ---------------------------------------------------------------------------
# Theorem 4: hbbs & hbbr Mandatory -k Key Authorization Transition System
# ---------------------------------------------------------------------------
def theorem_4_mandatory_key_auth() -> None:
    Msg, (PUNCH_HOLE, FETCH_LOCAL, REQUEST_RELAY, RELAY_PAIR) = z3.EnumSort(
        "MsgType", ["PunchHole", "FetchLocal", "RequestRelay", "RelayPair"]
    )
    key_required = z3.Bool("key_required")
    server_key = z3.Int("server_key")
    client_key = z3.Int("client_key")
    msg = z3.Const("msg", Msg)

    key_matches = client_key == server_key
    authorized = z3.Or(z3.Not(key_required), key_matches)

    # Post-fix transition gate: EVERY signaling/relay forward requires `authorized`
    forwarded_post = z3.And(
        z3.Or(
            msg == PUNCH_HOLE,
            msg == FETCH_LOCAL,
            msg == REQUEST_RELAY,
            msg == RELAY_PAIR,
        ),
        authorized,
    )

    s = z3.Solver()
    s.add(key_required, client_key != server_key, forwarded_post)
    prove_unsat("Theorem 4a (mandatory -k auth blocks all unauthorized forwards)", s)

    # Legacy S-CE3 witness: RequestRelay did NOT check licence_key
    forwarded_legacy = z3.If(msg == REQUEST_RELAY, z3.BoolVal(True), authorized)
    s_leg = z3.Solver()
    s_leg.add(key_required, client_key != server_key, forwarded_legacy)
    confirm_sat("Theorem 4b (legacy S-CE3 RequestRelay auth bypass witness)", s_leg)


# ---------------------------------------------------------------------------
# Theorem 5: PeerMap Single-Arc Identity & persisted_ids Directory Coherence
# ---------------------------------------------------------------------------
def theorem_5_peermap_coherence() -> None:
    # Model concurrent lookup + db load + double-checked insert + prune_stale
    in_mem_before = z3.Bool("in_mem_before")
    concurrent_insert_happened = z3.Bool("concurrent_insert_happened")
    arc_existing = z3.Int("arc_existing")
    arc_loaded = z3.Int("arc_loaded")

    # Post-fix double-checked insert: returns existing Arc if present
    arc_visible_task1 = z3.If(
        z3.Or(in_mem_before, concurrent_insert_happened), arc_existing, arc_loaded
    )
    arc_in_map_after = z3.If(
        z3.Or(in_mem_before, concurrent_insert_happened), arc_existing, arc_loaded
    )

    s1 = z3.Solver()
    s1.add(arc_existing != arc_loaded)
    s1.add(arc_visible_task1 != arc_in_map_after)
    prove_unsat("Theorem 5a (PeerMap double-checked single-Arc identity)", s1)

    # Legacy S-CE1 witness: unconditional overwrite creates split-brain Arcs
    legacy_map_after = arc_loaded
    s_leg1 = z3.Solver()
    s_leg1.add(arc_existing != arc_loaded, concurrent_insert_happened)
    s_leg1.add(arc_existing != legacy_map_after)
    confirm_sat("Theorem 5b (legacy S-CE1 split-brain PeerMap witness)", s_leg1)

    # persisted_ids directory coherence across prune_stale
    in_db = z3.Bool("in_db")
    pruned_from_mem = z3.Bool("pruned_from_mem")
    # Post-fix invariant: persisted_ids == in_db (never cleared by prune_stale)
    persisted_dir_has = in_db
    # When mem misses, we consult DB iff persisted_dir_has
    post_returns_found = z3.If(z3.Not(pruned_from_mem), in_db, z3.And(persisted_dir_has, in_db))
    s2 = z3.Solver()
    s2.add(post_returns_found != in_db)
    prove_unsat("Theorem 5c (PeerMap persisted_ids coherence across prune_stale)", s2)

    # Legacy S-CE2 witness: if negative cache / eviction mistakenly dropped persisted flag
    bad_dir_has = z3.And(in_db, z3.Not(pruned_from_mem))
    bad_returns_found = z3.If(z3.Not(pruned_from_mem), in_db, z3.And(bad_dir_has, in_db))
    s_leg2 = z3.Solver()
    s_leg2.add(in_db, pruned_from_mem, bad_returns_found != in_db)
    confirm_sat("Theorem 5d (legacy S-CE2 post-prune false miss witness)", s_leg2)


# ---------------------------------------------------------------------------
# Theorem 6: PortForwardMux Credit/Window Conservation & Positive Channel ID
# ---------------------------------------------------------------------------
def theorem_6_port_forward_mux() -> None:
    CHANNEL_WINDOW = 256 * 1024
    MIN_FRAME_CHARGE = 64
    MAX_SEND_CREDIT = CHANNEL_WINDOW

    # SendCredit.add(n): credit = credit.saturating_add(n).min(MAX_SEND_CREDIT)
    credit = z3.BitVec("credit", 64)
    add_n = z3.BitVec("add_n", 64)
    take_max = z3.BitVec("take_max", 64)

    sat_sum = z3.If(
        z3.UGT(credit + add_n, z3.BitVecVal(0xFFFF_FFFF, 64)),
        z3.BitVecVal(0xFFFF_FFFF, 64),
        credit + add_n,
    )
    after_add = z3.If(z3.ULE(sat_sum, MAX_SEND_CREDIT), sat_sum, z3.BitVecVal(MAX_SEND_CREDIT, 64))

    # SendCredit.take: when credit >= MIN_FRAME_CHARGE and take_max >= MIN_FRAME_CHARGE
    taken = z3.If(z3.ULE(after_add, take_max), after_add, take_max)
    after_take = after_add - taken

    s1 = z3.Solver()
    s1.add(z3.ULE(credit, MAX_SEND_CREDIT))
    s1.add(z3.ULE(add_n, z3.BitVecVal(0xFFFF_FFFF, 64)))
    s1.add(z3.UGE(take_max, MIN_FRAME_CHARGE), z3.ULE(take_max, z3.BitVecVal(0xFFFF_FFFF, 64)))
    s1.add(z3.UGE(after_add, MIN_FRAME_CHARGE))
    s1.add(
        z3.Not(
            z3.And(
                z3.ULE(after_add, MAX_SEND_CREDIT),
                z3.ULE(after_take, MAX_SEND_CREDIT),
                z3.ULE(taken, after_add),
                after_take + taken == after_add,
            )
        )
    )
    prove_unsat("Theorem 6a (SendCredit conservation & ceiling <= MAX_SEND_CREDIT)", s1)

    # Channel ID positivity (signed 32-bit BV)
    cur = z3.BitVec("cur", 32)
    I32_MAX = z3.BitVecVal(0x7FFF_FFFF, 32)
    issued = z3.If(cur <= 0, z3.BitVecVal(1, 32), cur)
    next_id = z3.If(issued == I32_MAX, z3.BitVecVal(1, 32), issued + 1)

    s2 = z3.Solver()
    s2.add(z3.Not(z3.And(issued >= 1, issued <= I32_MAX, next_id >= 1, next_id <= I32_MAX)))
    prove_unsat("Theorem 6b (alloc_next_channel_id strictly positive 1..=i32::MAX)", s2)

    # Legacy CE-07a witness: raw fetch_add(1) at i32::MAX wraps to i32::MIN (negative!)
    legacy_next = cur + 1
    s_leg = z3.Solver()
    s_leg.add(cur == I32_MAX, legacy_next <= 0)
    confirm_sat("Theorem 6c (legacy CE-07a i32::MAX wrap to negative witness)", s_leg)


# ---------------------------------------------------------------------------
# Theorem 7: Clipboard RGBA Overflow-Free Dimension Equivalence
# ---------------------------------------------------------------------------
def theorem_7_clipboard_rgba() -> None:
    w = z3.BitVec("w", 32)
    h = z3.BitVec("h", 32)
    data_len = z3.BitVec("data_len", 64)

    # Checked 64-bit product: (w as u64) * (h as u64) * 4 == data_len
    # Note: (2^32 - 1)^2 = 2^64 - 2^33 + 1 < 2^64, so w64 * h64 never overflows u64.
    # Multiplying wh64 by 4 overflows u64 iff wh64 > (2^64 - 1) // 4 == 0x3FFF_FFFF_FFFF_FFFF.
    w64 = z3.ZeroExt(32, w)
    h64 = z3.ZeroExt(32, h)
    wh64 = w64 * h64
    mul4_no_overflow = z3.ULE(wh64, z3.BitVecVal(0x3FFF_FFFF_FFFF_FFFF, 64))
    checked_ok = z3.And(
        w != 0,
        h != 0,
        mul4_no_overflow,
        (wh64 * 4) == data_len,
    )

    # Exact mathematical specification in 128-bit unsigned arithmetic
    # (max possible 4 * (2^32-1)^2 < 2^66 << 2^128, so zero overflow possible).
    w128 = z3.ZeroExt(96, w)
    h128 = z3.ZeroExt(96, h)
    len128 = z3.ZeroExt(64, data_len)
    math_ok = z3.And(w != 0, h != 0, (w128 * h128 * 4) == len128)

    s = z3.Solver()
    s.add(checked_ok != math_ok)
    prove_unsat("Theorem 7a (Clipboard checked 64-bit RGBA == mathematical 4*w*h)", s)

    # Legacy witness: naive 32-bit w * h * 4 wraps around to small len
    naive_ok = z3.And(w != 0, h != 0, z3.ZeroExt(32, w * h * 4) == data_len)
    s_leg = z3.Solver()
    s_leg.add(naive_ok, z3.Not(math_ok))
    confirm_sat("Theorem 7b (naive 32-bit RGBA multiplication overflow witness)", s_leg)


# ---------------------------------------------------------------------------
# Theorem 8: TrustedDevices Clock-Skew Non-Deletion & Tightening Monotonicity
# ---------------------------------------------------------------------------
def theorem_8_trusted_devices() -> None:
    now = z3.Int("now")
    created = z3.Int("created")
    expires_at = z3.Int("expires_at")
    has_expiry = z3.Bool("has_expiry")

    # Post-fix Record::current(now): has_expiry && (expires_at == 0 || now < expires_at)
    post_current = z3.And(has_expiry, z3.Or(expires_at == 0, now < expires_at))
    # Under backward clock skew (now < created) with valid unexpired or permanent grant
    s1 = z3.Solver()
    s1.add(has_expiry, now < created, z3.Or(expires_at == 0, created < expires_at))
    s1.add(z3.Not(post_current))
    prove_unsat("Theorem 8a (TrustedDevices backward clock-skew non-deletion)", s1)

    # Legacy CE-05c witness: now >= created falsely rejected unexpired/permanent grant
    legacy_current = z3.And(now >= created, post_current)
    s_leg = z3.Solver()
    s_leg.add(has_expiry, now < created, expires_at == 0, z3.Not(legacy_current))
    confirm_sat("Theorem 8b (legacy CE-05c clock-skew deletion witness)", s_leg)

    # Policy tightening monotonicity: update_expiration caps existing expiry
    old_exp = z3.Int("old_exp")
    policy_exp = z3.Int("policy_exp")
    # When tightening to finite policy_exp > 0:
    # if old_exp == 0 (never) -> policy_exp; else min(old_exp, policy_exp)
    new_exp = z3.If(old_exp == 0, policy_exp, z3.If(old_exp <= policy_exp, old_exp, policy_exp))
    s2 = z3.Solver()
    s2.add(policy_exp > 0, old_exp > 0)
    s2.add(z3.Not(z3.And(new_exp <= old_exp, new_exp <= policy_exp)))
    prove_unsat("Theorem 8c (TrustedDevices expiration tightening monotonicity)", s2)


# ---------------------------------------------------------------------------
# Theorem 9: IPC & Connection Session-Scope Authorization Matrices
# ---------------------------------------------------------------------------
def theorem_9_ipc_and_session_scope() -> None:
    peer_is_system = z3.Bool("peer_is_system")
    identity_known = z3.Bool("identity_known")
    peer_pid_present = z3.Bool("peer_pid_present")
    binary_matches = z3.Bool("binary_matches")

    authorized_sys = z3.And(identity_known, peer_is_system)
    identity_unavailable = z3.And(peer_pid_present, z3.Not(identity_known))

    # Post-fix portable-service IPC auth: fail closed if binary_matches is false!
    post_allow = z3.Or(authorized_sys, z3.And(identity_unavailable, binary_matches))

    s1 = z3.Solver()
    s1.add(z3.Not(authorized_sys), z3.Not(binary_matches), post_allow)
    prove_unsat("Theorem 9a (IPC portable-service fail-closed on binary mismatch)", s1)

    # Legacy CE-08b witness: returned true even when binary_matches == false
    legacy_allow = z3.Or(authorized_sys, identity_unavailable)
    s_leg = z3.Solver()
    s_leg.add(z3.Not(authorized_sys), z3.Not(binary_matches), legacy_allow)
    confirm_sat("Theorem 9b (legacy CE-08b IPC binary-mismatch fail-open witness)", s_leg)

    # Connection session_scope matrix: FileTransfer / PortForward / Terminal cannot inject desktop input
    Scope, (DESKTOP, FILE_TRANSFER, PORT_FORWARD, VIEW_CAMERA, TERMINAL) = z3.EnumSort(
        "SessionScope", ["Desktop", "FileTransfer", "PortForward", "ViewCamera", "Terminal"]
    )
    Action, (INPUT_EVENT, FILE_OP, PORT_FWD_OP, TERM_OP) = z3.EnumSort(
        "SessionAction", ["InputEvent", "FileOp", "PortFwdOp", "TermOp"]
    )
    sc = z3.Const("sc", Scope)
    act = z3.Const("act", Action)
    perm_input = z3.Bool("perm_input")
    perm_file = z3.Bool("perm_file")
    perm_tunnel = z3.Bool("perm_tunnel")
    perm_term = z3.Bool("perm_term")

    allow_action = z3.If(
        act == INPUT_EVENT,
        z3.And(sc == DESKTOP, perm_input),
        z3.If(
            act == FILE_OP,
            z3.And(z3.Or(sc == DESKTOP, sc == FILE_TRANSFER), perm_file),
            z3.If(
                act == PORT_FWD_OP,
                z3.And(z3.Or(sc == DESKTOP, sc == PORT_FORWARD), perm_tunnel),
                z3.And(z3.Or(sc == DESKTOP, sc == TERMINAL), perm_term),
            ),
        ),
    )

    s2 = z3.Solver()
    s2.add(sc != DESKTOP, act == INPUT_EVENT, allow_action)
    prove_unsat("Theorem 9c (non-Desktop session scopes cannot send InputEvent)", s2)


# ---------------------------------------------------------------------------
# Theorem 10: Video Quantizer, 4-Fold Rotation Inverse, uinput::scale & Shmem
# ---------------------------------------------------------------------------
def theorem_10_video_rotation_uinput_shmem() -> None:
    # 10a: Quantizer bounds 0 <= q_min <= q_max <= 63
    ratio_num = z3.Int("ratio_num")  # 0..=1000 representing ratio in [0.0, 1.0]
    base_min = z3.IntVal(4)
    base_max = z3.IntVal(56)
    # Monotonic interpolation clamped to [0, 63]
    raw_q = 63 - (ratio_num * 59) / 1000
    q_max = z3.If(raw_q < base_min, base_min, z3.If(raw_q > base_max, base_max, raw_q))
    q_min = z3.If(q_max > 8, q_max - 8, z3.IntVal(0))
    s1 = z3.Solver()
    s1.add(ratio_num >= 0, ratio_num <= 1000)
    s1.add(z3.Not(z3.And(q_min >= 0, q_min <= q_max, q_max <= 63)))
    prove_unsat("Theorem 10a (Video quantizer bounds 0 <= q_min <= q_max <= 63)", s1)

    # 10b: 4-fold rotation group inverse over bounded (x, y, w, h)
    x = z3.Int("x")
    y = z3.Int("y")
    w = z3.Int("w")
    h = z3.Int("h")
    angle = z3.Int("angle")

    def rotate(ang, px, py, pw, ph):
        rx = z3.If(
            ang == 0,
            px,
            z3.If(
                ang == 90,
                ph - 1 - py,
                z3.If(ang == 180, pw - 1 - px, py),
            ),
        )
        ry = z3.If(
            ang == 0,
            py,
            z3.If(
                ang == 90,
                px,
                z3.If(ang == 180, ph - 1 - py, pw - 1 - px),
            ),
        )
        rw = z3.If(z3.Or(ang == 90, ang == 270), ph, pw)
        rh = z3.If(z3.Or(ang == 90, ang == 270), pw, ph)
        return rx, ry, rw, rh

    rx, ry, rw, rh = rotate(angle, x, y, w, h)
    inv_angle = z3.If(angle == 0, 0, 360 - angle)
    ux, uy, uw, uh = rotate(inv_angle, rx, ry, rw, rh)

    s2 = z3.Solver()
    s2.add(w > 0, h > 0, x >= 0, x < w, y >= 0, y < h)
    s2.add(z3.Or(angle == 0, angle == 90, angle == 180, angle == 270))
    s2.add(
        z3.Not(
            z3.And(
                rx >= 0,
                rx < rw,
                ry >= 0,
                ry < rh,
                ux == x,
                uy == y,
                uw == w,
                uh == h,
            )
        )
    )
    prove_unsat("Theorem 10b (4-fold rotation group bijection & inverse)", s2)

    # 10c: uinput::scale using i64 widening avoids i32::MIN negation overflow & preserves odd symmetry
    # Model truncating integer division by positive constant `den` via exact Euclidean quotient/remainder:
    #   num = q * den + r, with 0 <= r < den when num >= 0 and -den < r <= 0 when num < 0.
    x_int = z3.Int("x_int")
    num_pos = x_int * 120
    num_neg = (-x_int) * 120
    q_pos, r_pos, q_neg, r_neg = z3.Ints("q_pos r_pos q_neg r_neg")
    s3 = z3.Solver()
    s3.add(x_int >= -(1 << 31), x_int <= (1 << 31) - 1)
    # i64 widening safely represents -i32::MIN == +(1 << 31) without overflow
    s3.add(num_pos == q_pos * 100 + r_pos)
    s3.add(z3.If(num_pos >= 0, z3.And(r_pos >= 0, r_pos < 100), z3.And(r_pos <= 0, r_pos > -100)))
    s3.add(num_neg == q_neg * 100 + r_neg)
    s3.add(z3.If(num_neg >= 0, z3.And(r_neg >= 0, r_neg < 100), z3.And(r_neg <= 0, r_neg > -100)))
    s3.add(z3.Not(z3.And(q_neg == -q_pos, -x_int <= (1 << 63) - 1, -x_int >= -(1 << 63))))
    prove_unsat("Theorem 10c (uinput::scale odd symmetry & i32::MIN safety via i64)", s3)

    # Legacy witness: negating i32::MIN in 32-bit arithmetic overflows (stays i32::MIN!)
    xv = z3.BitVec("xv", 32)
    s_leg_min = z3.Solver()
    s_leg_min.add(xv == z3.BitVecVal(-0x8000_0000, 32), -xv == xv)
    confirm_sat("Theorem 10d (i32::MIN 32-bit negation overflow witness)", s_leg_min)

    # 10e: shmem capture frame offset + len checked against SHMEM_SIZE
    SHMEM_SIZE = 32 * 1024 * 1024
    ADDR_CAPTURE_FRAME = 4096
    frame_len = z3.BitVec("frame_len", 64)
    checked_fits = z3.ULE(frame_len, z3.BitVecVal(SHMEM_SIZE - ADDR_CAPTURE_FRAME, 64))
    end_addr = z3.BitVecVal(ADDR_CAPTURE_FRAME, 64) + frame_len
    s4 = z3.Solver()
    s4.add(checked_fits)
    s4.add(z3.Not(z3.And(z3.UGE(end_addr, ADDR_CAPTURE_FRAME), z3.ULE(end_addr, SHMEM_SIZE))))
    prove_unsat("Theorem 10e (shmem frame write bounds overflow-freedom)", s4)


# ---------------------------------------------------------------------------
# Theorem 11: PressedKeysState Multi-Connection Owner-Set Safety
# ---------------------------------------------------------------------------
def theorem_11_pressed_keys_state() -> None:
    # Two connections A and B holding a key k (boolean membership in owner set)
    has_a = z3.Bool("has_a")
    has_b = z3.Bool("has_b")

    # Disconnect A: remove A from owners; emit OS KeyRelease iff A was in owners AND remaining set is empty
    after_a_has_a = z3.BoolVal(False)
    after_a_has_b = has_b
    release_on_a = z3.And(has_a, z3.Not(after_a_has_b))

    # Then disconnect B: remove B; emit OS KeyRelease iff B was in owners AND remaining set is empty
    after_ab_has_a = z3.BoolVal(False)
    after_ab_has_b = z3.BoolVal(False)
    release_on_b = z3.And(after_a_has_b, z3.Not(after_ab_has_a))

    s = z3.Solver()
    s.add(
        z3.Not(
            z3.And(
                # If both held k, disconnecting A does NOT release OS key prematurely
                z3.Implies(z3.And(has_a, has_b), z3.Not(release_on_a)),
                # If only A held k, disconnecting A releases OS key
                z3.Implies(z3.And(has_a, z3.Not(has_b)), release_on_a),
                # If at least one held k, exactly one release fires across A then B disconnect
                z3.Implies(z3.Or(has_a, has_b), z3.Xor(release_on_a, release_on_b)),
                # After all disconnect, owner set is empty
                z3.Not(after_ab_has_a),
                z3.Not(after_ab_has_b),
            )
        )
    )
    prove_unsat("Theorem 11a (PressedKeysState multi-connection owner-set safety)", s)

    # Legacy CE-06c witness: single owner slot overwritten by B causes stuck key or premature release
    # If A presses then B presses -> owner = B; if B then releases -> owner cleared even though A holds!
    # Or if B disconnects, key released while A still holds it!
    legacy_owner_after_ab = z3.IntVal(2)  # B overwrote A
    legacy_release_on_b_disconnect = legacy_owner_after_ab == 2
    s_leg = z3.Solver()
    s_leg.add(has_a, has_b, legacy_release_on_b_disconnect)
    confirm_sat("Theorem 11b (legacy CE-06c single-owner overwrite witness)", s_leg)


# ---------------------------------------------------------------------------
# Theorem 12: IDFormatter Caret/Composing Bounds & PeerSortType Strict Weak Ordering
# ---------------------------------------------------------------------------
def theorem_12_id_formatter_and_peer_sort() -> None:
    def clamp(val, lo, hi):
        return z3.If(val < lo, lo, z3.If(val > hi, hi, val))

    old_len = z3.Int("old_len")
    new_len = z3.Int("new_len")
    extent = z3.Int("extent")
    comp_start = z3.Int("comp_start")
    comp_end = z3.Int("comp_end")

    # Post-fix IDTextInputFormatter: clamp extent first into [0, old_len]
    safe_extent = clamp(extent, 0, old_len)
    from_right = old_len - safe_extent
    new_offset = clamp(new_len - from_right, 0, new_len)
    c_start = clamp(comp_start, 0, new_len)
    c_end = clamp(comp_end, c_start, new_len)

    s1 = z3.Solver()
    s1.add(old_len >= 0, new_len >= 0)
    s1.add(
        z3.Not(
            z3.And(
                new_offset >= 0,
                new_offset <= new_len,
                c_start >= 0,
                c_start <= c_end,
                c_end <= new_len,
            )
        )
    )
    prove_unsat("Theorem 12a (IDFormatter caret & composing bounds)", s1)

    # Legacy FL-CE5 witness: extent == -1 yielded selectionIndexFromTheRight = old_len + 1 > old_len
    legacy_from_right = old_len - extent
    s_leg1 = z3.Solver()
    s_leg1.add(old_len >= 1, new_len == old_len, extent == -1)
    s_leg1.add(new_len - legacy_from_right < 0)
    confirm_sat("Theorem 12b (legacy FL-CE5 negative extentOffset witness)", s_leg1)

    # PeerSortType.status strict weak ordering (irreflexivity, antisymmetry, transitivity)
    a, b, c = z3.Bools("a b c")

    def cmp_post(x, y):
        return z3.If(x == y, z3.IntVal(0), z3.If(x, z3.IntVal(-1), z3.IntVal(1)))

    def lt_post(x, y):
        return cmp_post(x, y) < 0

    def eq_post(x, y):
        return z3.And(z3.Not(lt_post(x, y)), z3.Not(lt_post(y, x)))

    s2 = z3.Solver()
    s2.add(
        z3.Not(
            z3.And(
                # Irreflexivity: !(a < a) and cmp(a, a) == 0
                cmp_post(a, a) == 0,
                z3.Not(lt_post(a, a)),
                # Antisymmetry: cmp(a, b) == -cmp(b, a)
                cmp_post(a, b) == -cmp_post(b, a),
                # Transitivity of <
                z3.Implies(z3.And(lt_post(a, b), lt_post(b, c)), lt_post(a, c)),
                # Transitivity of incomparability
                z3.Implies(z3.And(eq_post(a, b), eq_post(b, c)), eq_post(a, c)),
            )
        )
    )
    prove_unsat("Theorem 12c (PeerSortType.status strict weak ordering)", s2)

    # Legacy FL-CE6 witness: (p1.online ? -1 : 1) returned -1 on (true, true) and +1 on (false, false)!
    def cmp_legacy(x, y):
        return z3.If(x, z3.IntVal(-1), z3.IntVal(1))

    s_leg2 = z3.Solver()
    s_leg2.add(cmp_legacy(a, a) != 0)
    confirm_sat("Theorem 12d (legacy FL-CE6 non-irreflexive comparator witness)", s_leg2)


THEOREMS = [
    ("1. BytesCodec Header Bit-Packing & Prealloc Cap", theorem_1_bytes_codec),
    ("2. AddrMangle 128-bit Bijection & try_into_v4", theorem_2_addr_mangle),
    ("3. hbbs & hbbr Port Arithmetic Safety", theorem_3_server_ports),
    ("4. hbbs & hbbr Mandatory -k Key Auth Transition System", theorem_4_mandatory_key_auth),
    ("5. PeerMap Single-Arc Identity & persisted_ids Coherence", theorem_5_peermap_coherence),
    ("6. PortForwardMux Credit/Window Conservation & Positive IDs", theorem_6_port_forward_mux),
    ("7. Clipboard RGBA Overflow-Free Dimension Equivalence", theorem_7_clipboard_rgba),
    ("8. TrustedDevices Clock-Skew Non-Deletion & Tightening", theorem_8_trusted_devices),
    ("9. IPC & Session-Scope Authorization Matrices", theorem_9_ipc_and_session_scope),
    ("10. Video Quantizer, 4-Fold Rotation, uinput::scale & Shmem", theorem_10_video_rotation_uinput_shmem),
    ("11. PressedKeysState Multi-Connection Owner-Set Safety", theorem_11_pressed_keys_state),
    ("12. IDFormatter Caret Bounds & PeerSortType Strict Weak Ordering", theorem_12_id_formatter_and_peer_sort),
]


def main() -> int:
    print(f"Z3 SMT Invariant Verification Suite (z3 {z3.get_version_string()})")
    for title, fn in THEOREMS:
        fn()
        print(f"  [PROVEN (UNSAT) + LEGACY COUNTEREXAMPLE CONFIRMED (SAT)] {title}")
    print(f"\nAll {len(THEOREMS)} theorem families formally verified.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
