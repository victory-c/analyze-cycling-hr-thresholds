import Toybox.Lang;

//! Pure threshold logic, ported from scripts/calculate_hr_zones.py and
//! scripts/analyze_field_hr.py so the device and the desktop helpers agree.
module HrModel {

    //! Plausible HR range; samples outside it are discarded. The upper end is
    //! what one byte of the window buffer holds: a larger value would crash.
    const HR_MIN = 25;
    const HR_MAX = 255;
    const HIST_BINS = 231;

    //! Lower BPM bounds of Z2..Z5 for the dual-threshold five-zone model, or
    //! null when the anchors are invalid or rounding empties a zone.
    //! Integer division gives floor(0.90 * x) exactly, matching the Python helper.
    function zoneLowerBounds(vt1 as Number, lthr as Number) as Array<Number>? {
        if (vt1 < 30 || vt1 >= lthr || lthr > 260) {
            return null;
        }
        var z1Upper = (9 * vt1) / 10;
        var z3Upper = (9 * lthr) / 10;
        if (z1Upper + 1 > vt1 - 1 || vt1 > z3Upper || z3Upper + 1 > lthr - 1) {
            return null;
        }
        return [z1Upper + 1, vt1, z3Upper + 1, lthr];
    }

    //! Garmin profile zones ([z1 min, z1 max, ..., z5 max]) as Z2..Z5 lower bounds.
    function profileLowerBounds(zones as Array<Number>?) as Array<Number>? {
        if (zones == null || zones.size() < 5) {
            return null;
        }
        return [zones[1] + 1, zones[2] + 1, zones[3] + 1, zones[4] + 1];
    }

    //! Zone number 1..5 for an HR value given Z2..Z5 lower bounds.
    function zoneFor(hr as Number, lowers as Array<Number>) as Number {
        var zone = 1;
        for (var i = 0; i < lowers.size(); i++) {
            if (hr >= lowers[i]) {
                zone = i + 2;
            }
        }
        return zone;
    }

    //! An LTHR usable on its own, without a VT1.
    function validLthr(lthr as Number) as Boolean {
        return lthr >= 30 && lthr <= HR_MAX;
    }

    //! Physiological domain 0..2: below VT1, VT1 through below LTHR, at or above LTHR.
    //! Without a VT1 (0) domain 0 stays empty and domain 1 is everything below LTHR.
    function domainFor(hr as Number, vt1 as Number, lthr as Number) as Number {
        if (hr >= lthr) {
            return 2;
        }
        return hr >= vt1 ? 1 : 0;
    }

    //! Best continuous rolling-window HR means over 1 Hz runs.
    //! Gaps up to maxGap seconds are linearly interpolated; longer gaps (sensor
    //! dropout, auto-pause) end the run, exactly like interpolate_seconds().
    class Tracker {
        public var windows as Array<Number>;
        public var best as Array<Float?>;
        public var domainSeconds as Array<Number> = [0, 0, 0];
        public var maxGap as Number;

        private var _vt1 as Number = 0;
        private var _lthr as Number = 0;
        //! Seconds spent at each bpm from HR_MIN, so the domains can be
        //! recounted when the thresholds change during a ride.
        private var _hist as Array<Number>;
        private var _buf as ByteArray;
        private var _size as Number;
        private var _idx as Number = 0;
        private var _runLen as Number = 0;
        private var _sums as Array<Number>;
        private var _lastT as Number? = null;
        private var _lastHr as Number = 0;

        public function initialize(windowSeconds as Array<Number>, maxGapSeconds as Number) {
            windows = windowSeconds;
            maxGap = maxGapSeconds;
            _size = 1;
            for (var i = 0; i < windows.size(); i++) {
                if (windows[i] > _size) {
                    _size = windows[i];
                }
            }
            _buf = new [_size]b;
            _sums = new Array<Number>[windows.size()];
            best = new Array<Float?>[windows.size()];
            for (var i = 0; i < windows.size(); i++) {
                _sums[i] = 0;
            }
            _hist = new Array<Number>[HIST_BINS];
            for (var i = 0; i < HIST_BINS; i++) {
                _hist[i] = 0;
            }
        }

        //! Set the anchors (0 = unknown) and recount the ride so far with them.
        public function setThresholds(vt1 as Number, lthr as Number) as Void {
            _vt1 = vt1;
            _lthr = lthr;
            recountDomains();
        }

        private function recountDomains() as Void {
            domainSeconds = [0, 0, 0];
            if (_lthr <= 0) {
                return;
            }
            for (var i = 0; i < HIST_BINS; i++) {
                domainSeconds[domainFor(i + HR_MIN, _vt1, _lthr)] += _hist[i];
            }
        }

        //! Everything worth keeping across a restart, as Storage-safe values.
        //! The rolling windows are left out: a restart takes longer than maxGap,
        //! so the run they belong to has ended anyway.
        public function snapshot() as Array {
            var saved = new Array<Float>[best.size()];
            for (var i = 0; i < best.size(); i++) {
                var value = best[i];
                saved[i] = value == null ? 0.0 : value; // 0 = window not reached yet
            }
            return [saved, _hist];
        }

        //! Load a snapshot() of the same ride. Returns false, changing nothing,
        //! when the data does not have the expected shape.
        public function restore(state as Object?) as Boolean {
            if (!(state instanceof Array) || state.size() != 2) {
                return false;
            }
            var savedBest = state[0];
            var savedHist = state[1];
            if (!(savedBest instanceof Array) || savedBest.size() != windows.size()
                    || !(savedHist instanceof Array) || savedHist.size() != HIST_BINS) {
                return false;
            }
            for (var i = 0; i < HIST_BINS; i++) {
                if (!(savedHist[i] instanceof Number)) {
                    return false;
                }
            }
            for (var i = 0; i < windows.size(); i++) {
                if (!(savedBest[i] instanceof Float)) {
                    return false;
                }
            }
            for (var i = 0; i < windows.size(); i++) {
                var value = savedBest[i] as Float;
                best[i] = value > 0 ? value : null;
            }
            _hist = savedHist as Array<Number>;
            recountDomains();
            return true;
        }

        //! Feed one observation; t is wall-clock seconds, hr may be null.
        public function addSample(t as Number, hr as Number?) as Void {
            if (hr == null || hr < HR_MIN || hr > HR_MAX) {
                return;
            }
            var lastT = _lastT;
            if (lastT == null) {
                push(hr);
            } else {
                var gap = t - lastT;
                if (gap <= 0) {
                    return;
                }
                if (gap > maxGap) {
                    breakRun();
                    push(hr);
                } else {
                    var delta = hr - _lastHr;
                    for (var step = 1; step <= gap; step++) {
                        var value = _lastHr + delta * step / gap.toFloat();
                        push((value + 0.5).toNumber());
                    }
                }
            }
            _lastT = t;
            _lastHr = hr;
        }

        public function breakRun() as Void {
            _runLen = 0;
            for (var i = 0; i < _sums.size(); i++) {
                _sums[i] = 0;
            }
        }

        private function push(hr as Number) as Void {
            // Subtract the sample leaving each window before the slot is overwritten.
            for (var i = 0; i < windows.size(); i++) {
                if (_runLen >= windows[i]) {
                    _sums[i] -= _buf[(_idx - windows[i] + _size) % _size];
                }
                _sums[i] += hr;
            }
            _buf[_idx] = hr;
            _idx = (_idx + 1) % _size;
            _runLen++;
            for (var i = 0; i < windows.size(); i++) {
                if (_runLen >= windows[i]) {
                    var mean = _sums[i].toFloat() / windows[i];
                    var current = best[i];
                    if (current == null || mean > current) {
                        best[i] = mean;
                    }
                }
            }
            _hist[hr - HR_MIN]++;
            if (_lthr > 0) {
                domainSeconds[domainFor(hr, _vt1, _lthr)]++;
            }
        }

        public function domainTotal() as Number {
            return domainSeconds[0] + domainSeconds[1] + domainSeconds[2];
        }

        //! Whole-percent share of time in a domain, or null with no data.
        public function domainPct(domain as Number) as Number? {
            var total = domainTotal();
            if (total == 0) {
                return null;
            }
            return (100.0 * domainSeconds[domain] / total + 0.5).toNumber();
        }
    }
}
