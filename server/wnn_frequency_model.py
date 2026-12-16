# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""H-04d: 頻度共有の隔離モデル。RPC/HTTP/DB/ファイルへの接続機能は持たない。

Storeの一括置換とGateの排他は仮定であり、実OSで検証済みの機能ではない。
通常の確率学習そのものの再現ではなく、観測された値からの統合を検証する。
"""
from contextlib import contextmanager
from copy import deepcopy
from math import isqrt

MAX_TOTAL = 9007199254740991


class ReviewRequired(RuntimeError):
    """値から推測せず、保全・照合が必要。"""


class Deferred(RuntimeError):
    """別の処理が使用中。記録を変えず延期する。"""


class Conflict(ValueError):
    """要求IDの内容変更や世代の不一致。"""


def nonnegative(value):
    if type(value) is not int or not 0 <= value <= MAX_TOTAL:
        raise ValueError("invalid nonnegative integer")
    return value


def expand(encoded):
    if type(encoded) is not int or not 0 <= encoded <= 127:
        raise ValueError("invalid encoded frequency")
    if encoded == 127:
        return -1
    if encoded <= 4:
        return encoded
    c = encoded >> 2
    return (encoded - (c << 1)) * (c + 1) + (c >> 1)


def quantize(value):
    """asshuku/motoni2に対応する計算。上限で先に制限しC整数桁あふれを避ける。"""
    nonnegative(value)
    value = min(value, expand(126))
    if value <= 4:
        return value
    twice = 2 * value
    c = (isqrt(twice + 1) + 1) & ~1
    encoded = min(c + twice // c - 2, 126)
    return expand(encoded)


class Server:
    """一つの語について、語彙の時刻順と世代別の累積寄与を保持する。"""
    def __init__(self, base=4, participants=("server", "a", "b")):
        self.epoch = "epoch-1"
        self.participants = frozenset(participants)
        self.events = {"initial-add": (0, "add")}
        self.vocabulary_sequence = 0
        self.receipts = {}
        self.ledgers = {}
        self.rebase_required = False
        self.initialize(base)

    def lifecycle(self):
        rows = sorted((time, ident, op) for ident, (time, op) in self.events.items())
        if rows[-1][2] == "delete":
            return None
        deletes = [ident for _, ident, op in rows if op == "delete"]
        return "after:" + deletes[-1] if deletes else "initial"

    def initialize(self, base):
        nonnegative(base)
        if quantize(base) != base:
            raise ValueError("initial base must be an observable value")
        generation = self.lifecycle()
        if generation is None:
            raise Conflict("cannot initialize an absent word")
        if generation in self.ledgers:
            raise Conflict("existing generation needs explicit epoch recovery")
        self.ledgers[generation] = {"base": base, "totals": {}, "revision": 0}
        self.rebase_required = False

    def vocabulary(self, ident, time, operation):
        if operation not in ("add", "delete") or type(time) is not int:
            raise ValueError("invalid vocabulary event")
        event = (time, operation)
        if ident in self.events:
            if self.events[ident] != event:
                raise Conflict("vocabulary ID reused with changed content")
            return
        before = self.lifecycle()
        self.events[ident] = event
        self.vocabulary_sequence += 1
        after = self.lifecycle()
        # 到着順でなく、完全な既知履歴で削除境界を求める。
        if before is not None and after is not None and before != after:
            self.rebase_required = True

    def snapshot(self):
        generation = self.lifecycle()
        if self.rebase_required or generation not in self.ledgers:
            raise ReviewRequired("word absent or generation needs initialization")
        ledger = self.ledgers[generation]
        return deepcopy(dict(ledger, epoch=self.epoch, generation=generation,
                             vocabulary_sequence=self.vocabulary_sequence,
                             target=ledger["base"] + sum(ledger["totals"].values())))

    def contribute(self, request_id, participant, total, epoch=None, generation=None):
        nonnegative(total)
        if participant not in self.participants:
            raise Conflict("unknown participant")
        epoch = self.epoch if epoch is None else epoch
        generation = self.lifecycle() if generation is None else generation
        body = (epoch, generation, participant, total)
        if request_id in self.receipts:
            if self.receipts[request_id] != body:
                raise Conflict("request ID reused with changed content")
            return "replayed"  # 旧世代の再送でも現行世代へは適用しない。
        snapshot = self.snapshot()
        if epoch != self.epoch or generation != snapshot["generation"]:
            raise Conflict("epoch or word generation mismatch")
        ledger = self.ledgers[generation]
        previous = ledger["totals"].get(participant, 0)
        candidate = dict(ledger["totals"], **{participant: max(previous, total)})
        nonnegative(ledger["base"] + sum(candidate.values()))
        if total > previous:
            ledger["totals"] = candidate
            ledger["revision"] += 1
        self.receipts[request_id] = body
        return "accepted" if total > previous else "unchanged"


class Store:
    """一括の永続記録を仮定。実ファイルの原子性・耐久性は検証しない。"""
    def __init__(self, state):
        self.durable = deepcopy(state)

    def read(self):
        return deepcopy(self.durable)

    def commit(self, state):
        self.durable = deepcopy(state)


class Target:
    """メモリ値と保存値を分けた仮想jserver。"""
    def __init__(self, frequency=4, now=0):
        self.frequency = frequency
        self.now = now
        self.saved_frequency = frequency
        self.saved_now = now
        self.present = True
        self.matches = 1
        self.generation = "initial"
        self.serial = 10
        self.vocabulary_sequence = 0
        self.vocabulary_pending = False
        self.writes = 0
        self.saves = 0

    def set_frequency(self, value):
        self.frequency = quantize(value)
        self.writes += 1  # nowは変更しない。

    def save(self):
        self.saved_frequency = self.frequency
        self.saved_now = self.now
        self.saves += 1


class Gate:
    """協調する操作の共通排他を仮定。実flockや非協調クライアントは範囲外。"""
    def __init__(self, store):
        self.store = store
        self.held = False

    @contextmanager
    def acquire(self):
        if self.held:
            raise Deferred("target busy")
        pending = self.store.read()["pending"]
        if pending and pending["phase"] != "prepared":
            raise ReviewRequired("uncertain application blocks target changes")
        self.held = True
        try:
            yield
        finally:
            self.held = False

    def edit(self, action):
        with self.acquire():
            action()


class Replica:
    def __init__(self, participant="a", base=4, target=None, store=None, gate=None):
        self.target = Target(base) if target is None else target
        self.store = store or Store({
            "participant": participant, "base": base, "epoch": "epoch-1",
            "generation": "initial", "serial": self.target.serial,
            "reference": base, "total": 0, "known": {}, "revision": -1,
            "vocabulary_sequence": 0, "pending": None,
        })
        self.gate = gate or Gate(self.store)

    def restart(self):
        return Replica(target=self.target, store=self.store, gate=self.gate)

    def _check_target(self, state):
        target = self.target
        if (not target.present or target.matches != 1 or target.frequency < 0
                or quantize(target.frequency) != target.frequency
                or target.generation != state["generation"]
                or target.serial != state["serial"] or target.vocabulary_pending):
            raise ReviewRequired("ambiguous or changed target")

    def _capture(self, state):
        self._check_target(state)
        difference = self.target.frequency - state["reference"]
        if difference < 0:
            raise ReviewRequired("frequency decreased")
        state["total"] = nonnegative(state["total"] + difference)
        state["reference"] = self.target.frequency

    def observe(self):
        with self.gate.acquire():
            state = self.store.read()
            if state["pending"]:
                raise ReviewRequired("recover prepared plan before observing")
            self._capture(state)
            self.store.commit(state)
            return state["total"]

    def recover(self):
        state = self.store.read()
        pending = state["pending"]
        if not pending:
            return "stable"
        if pending["phase"] != "prepared":
            raise ReviewRequired("do not infer success from current frequency")
        with self.gate.acquire():
            self._check_target(state)
            state["pending"] = None
            self.store.commit(state)
        return "replan"

    def apply(self, snapshot, checkpoint=lambda point: None):
        with self.gate.acquire():
            state = self.store.read()
            if state["pending"]:
                raise ReviewRequired("recover prepared plan first")
            self._check_target(state)
            if (snapshot["epoch"] != state["epoch"]
                    or snapshot["generation"] != state["generation"]
                    or snapshot["base"] != state["base"]):
                raise Conflict("snapshot identity changed")
            if self.target.vocabulary_sequence < snapshot["vocabulary_sequence"]:
                raise Deferred("receive and save vocabulary first")
            if snapshot["revision"] < state["revision"]:
                return "stale"
            self._capture(state)
            totals = dict(state["known"])
            for participant, value in snapshot["totals"].items():
                totals[participant] = max(totals.get(participant, 0), nonnegative(value))
            owner = state["participant"]
            if totals.get(owner, 0) > state["total"]:
                # 復元・複製等で自端末の累積記録が欠けた可能性。
                raise ReviewRequired("server knows lost local contribution")
            totals[owner] = state["total"]
            goal = nonnegative(state["base"] + sum(totals.values()))
            pending = {"phase": "prepared", "before": self.target.frequency,
                       "goal": goal, "expected": quantize(goal)}
            state["known"] = totals
            state["revision"] = snapshot["revision"]
            state["vocabulary_sequence"] = snapshot["vocabulary_sequence"]
            state["pending"] = pending
            self.store.commit(state)
            checkpoint("prepared")
            pending["phase"] = "writing"
            self.store.commit(state)
            checkpoint("before_set")
            if self.target.frequency != pending["expected"]:
                self.target.set_frequency(goal)
            checkpoint("after_set")
            pending["phase"] = "applied"
            self.store.commit(state)
            checkpoint("applied")
            self.target.save()
            checkpoint("after_save")
            self._check_target(state)
            if self.target.frequency != pending["expected"]:
                raise ReviewRequired("unexpected readback")
            pending["phase"] = "saved"
            self.store.commit(state)
            checkpoint("saved")
            state["reference"] = self.target.frequency
            state["pending"] = None
            self.store.commit(state)
            checkpoint("complete")
            return "saved"
