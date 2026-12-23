// rustdesk-controller fork: drive the remote PC with a handheld's built-in
// controller (made for the AYN Thor, works with any Android gamepad).
//
// Android side: android/app/src/main/kotlin/com/carriez/flutter_hbb/GamepadBridge.kt
// Button table: README-CONTROLLER.md in the repo root.

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../models/input_model.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';

/// Android keycodes we care about.
class _K {
  static const dpadUp = 19, dpadDown = 20, dpadLeft = 21, dpadRight = 22;
  static const dpadCenter = 23, back = 4;
  static const a = 96, b = 97, x = 99, y = 100;
  static const l1 = 102, r1 = 103, l2 = 104, r2 = 105;
  static const l3 = 106, r3 = 107, start = 108, select = 109;
}

class GamepadController {
  static const _channel = MethodChannel('rd_gamepad');

  // ---- Tuning (change here, rebuild) ----
  static const double stickDeadzone = 0.15;
  static const double maxCursorSpeed = 1600; // remote pixels / second at full tilt
  static const double minCursorSpeed = 40; // just past the deadzone
  static const double cursorCurve = 2.2; // >1 = more precision near centre
  static const double precisionFactor = 0.3; // R3 slow mode
  static const double maxScrollTicksPerSec = 22;
  static const double triggerDown = 0.55, triggerUp = 0.35;
  static const Duration repeatDelay = Duration(milliseconds: 380);
  static const Duration repeatEvery = Duration(milliseconds: 55);
  static const Duration tick = Duration(milliseconds: 8);
  static const Duration comboHold = Duration(seconds: 1); // hold Select+Start
  static const Duration bHoldForEsc = Duration(milliseconds: 500); // B tap = Undo, hold = Esc
  static const Duration yHoldToClose = Duration(milliseconds: 500); // Y tap = open, hold = close
  static const String _kOptMouseMode = 'rdpad-mouse-mode'; // 'N' = off

  final FFI ffi;
  final VoidCallback onOpenKeyboard; // force-open (never closes)
  final VoidCallback onCloseKeyboard;

  /// Called after the pad changes the PC's text, so the on-screen keyboard's text
  /// can follow: 'VK_BACK', 'VK_RETURN' or 'undo'.
  final void Function(String vk)? onPadKeySent;

  GamepadController(
      {required this.ffi,
      required this.onOpenKeyboard,
      required this.onCloseKeyboard,
      this.onPadKeySent});

  /// Controller-mouse mode. Off = the pad does nothing on the PC (Android keeps B/Back/Home).
  final ValueNotifier<bool> mouseMode = ValueNotifier<bool>(
      bind.getLocalFlutterOption(k: _kOptMouseMode) != 'N');

  // Select+Start combo state.
  bool _selectDown = false, _startDown = false, _bothWereDown = false;
  Timer? _comboTimer;

  InputModel get _input => ffi.inputModel;
  CursorModel get _cursor => ffi.cursorModel;

  double _lx = 0, _ly = 0, _rx = 0, _ry = 0;
  double _lt = 0, _rt = 0;
  int _hatX = 0, _hatY = 0;
  bool _ltAxisDown = false, _rtAxisDown = false;
  bool _l2KeyDown = false, _r2KeyDown = false;
  bool _leftHeld = false, _rightHeld = false, _middleHeld = false;
  bool _active = false, _focused = false;
  bool _blockLeftStick = false, _blockRightStick = false;
  bool _blockLt = false, _blockRt = false, _blockHatX = false, _blockHatY = false;
  bool _precision = false;
  Timer? _bTimer; // B: tap = Undo, hold = Esc
  bool _bFiredEsc = false;
  Timer? _yTimer; // Y: tap = open keyboard, hold = close it
  bool _yFiredClose = false;
  double _scrollAccX = 0, _scrollAccY = 0;

  Timer? _timer;
  final Stopwatch _clock = Stopwatch();
  Duration _lastTick = Duration.zero;

  // Held keys that auto-repeat: Android keycode -> repeat timer.
  final Map<int, Timer> _repeat = {};

  void start() {
    if (_active) return;
    _active = true;
    _focused = false;
    _channel.setMethodCallHandler(_onCall);
    _channel.invokeMethod('set_mode', mouseMode.value);
    _channel.invokeMethod('set_active', true);
    _clock
      ..reset()
      ..start();
    _lastTick = Duration.zero;
    // Wait for actual shaped stick input before starting the 8ms motion timer.
  }

  void stop() {
    _active = false;
    _focused = false;
    _channel.invokeMethod('set_active', false);
    _channel.setMethodCallHandler(null);
    _releaseAll();
    _clock.stop();
  }

  /// Let go of everything: held clicks, repeating keys, stick state.
  void _releaseAll({bool preserveCombo = false, bool blockHeldAxes = false}) {
    if (blockHeldAxes) {
      _blockLeftStick = _blockLeftStick || _moving(_lx, _ly);
      _blockRightStick = _blockRightStick || _moving(_rx, _ry);
      _blockLt = _blockLt || _ltAxisDown;
      _blockRt = _blockRt || _rtAxisDown;
      _blockHatX = _blockHatX || _hatX != 0;
      _blockHatY = _blockHatY || _hatY != 0;
    }
    _timer?.cancel();
    _timer = null;
    if (!preserveCombo) {
      _comboTimer?.cancel();
      _comboTimer = null;
      _selectDown = _startDown = _bothWereDown = false;
    }
    _bTimer?.cancel();
    _bTimer = null;
    _yTimer?.cancel();
    _yTimer = null;
    for (final t in _repeat.values) {
      t.cancel();
    }
    _repeat.clear();
    if (_leftHeld) _input.tapUp(MouseButtons.left);
    if (_rightHeld) _input.tapUp(MouseButtons.right);
    if (_middleHeld) _input.tapUp(MouseButtons.wheel);
    _leftHeld = _rightHeld = _middleHeld = false;
    _lx = _ly = _rx = _ry = _lt = _rt = 0;
    _ltAxisDown = _rtAxisDown = _l2KeyDown = _r2KeyDown = false;
    _hatX = _hatY = 0;
    _scrollAccX = _scrollAccY = 0;
  }

  // Android can't report the current held input while another display has focus.
  // Require a neutral sample for each axis before accepting it in a new epoch.
  void _requireNeutral() {
    _blockLeftStick = _blockRightStick = true;
    _blockLt = _blockRt = _blockHatX = _blockHatY = true;
  }

  /// Turn controller-mouse mode on or off (toolbar button or Select+Start held).
  void setMouseMode(bool on, {bool preserveCombo = false}) {
    if (!on) _releaseAll(preserveCombo: preserveCombo, blockHeldAxes: true);
    if (on && !mouseMode.value) _requireNeutral();
    mouseMode.value = on;
    bind.setLocalFlutterOption(k: _kOptMouseMode, v: on ? 'Y' : 'N');
    _channel.invokeMethod('set_mode', on);
    showToast(on ? 'Controller mouse ON' : 'Controller mouse OFF',
        timeout: const Duration(milliseconds: 1200));
  }

  void toggleMouseMode() => setMouseMode(!mouseMode.value);

  /// Ask Android directly to show the soft keyboard.
  static void forceShowIme() => _channel.invokeMethod('force_ime');

  /// Explicit local menu action. Remote connection is deliberately left open.
  static Future<bool> returnToIgloo() async {
    try {
      return await _channel.invokeMethod<bool>('return_igloo') == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// The part of the canvas that isn't covered by the toolbar / status bar
  /// (set by the remote page). Used by [fitScreen].
  static Rect Function()? visibleArea;

  /// Select and Start: a tap does its normal job (on release); holding both toggles the mode.
  void _onComboKey(int code, bool down) {
    if (down) {
      if (code == _K.select) _selectDown = true;
      if (code == _K.start) _startDown = true;
      if (_selectDown && _startDown && !_bothWereDown) {
        _bothWereDown = true;
        _comboTimer?.cancel();
        _comboTimer = Timer(comboHold,
            () => setMouseMode(!mouseMode.value, preserveCombo: true));
      }
      return;
    }
    final wasDown = code == _K.select ? _selectDown : _startDown;
    if (code == _K.select) _selectDown = false;
    if (code == _K.start) _startDown = false;
    _comboTimer?.cancel();
    if (wasDown && !_bothWereDown && mouseMode.value) {
      if (code == _K.select) {
        _altTab();
      } else {
        _press('Meta'); // Windows key / Start menu
      }
    }
    if (!_selectDown && !_startDown) _bothWereDown = false;
  }

  Future<dynamic> _onCall(MethodCall call) async {
    if (!_active) return null;
    switch (call.method) {
      case 'focus':
        final focused = call.arguments == true;
        if (!focused) _releaseAll(blockHeldAxes: true);
        if (focused && !_focused) _requireNeutral();
        _focused = focused;
        break;
      case 'cancel':
        _releaseAll(blockHeldAxes: true);
        _requireNeutral();
        break;
      case 'axes':
        if (!_focused || !mouseMode.value) break;
        final v = (call.arguments as List).cast<num>();
        final lx = v[0].toDouble(), ly = v[1].toDouble();
        final rx = v[2].toDouble(), ry = v[3].toDouble();
        final lt = v[4].toDouble(), rt = v[5].toDouble();
        final hx = v[6].round(), hy = v[7].round();
        if (!_moving(lx, ly)) _blockLeftStick = false;
        if (!_moving(rx, ry)) _blockRightStick = false;
        if (lt < triggerUp) _blockLt = false;
        if (rt < triggerUp) _blockRt = false;
        if (hx == 0) _blockHatX = false;
        if (hy == 0) _blockHatY = false;
        _lx = _blockLeftStick ? 0 : lx;
        _ly = _blockLeftStick ? 0 : ly;
        _rx = _blockRightStick ? 0 : rx;
        _ry = _blockRightStick ? 0 : ry;
        _lt = _blockLt ? 0 : lt;
        _rt = _blockRt ? 0 : rt;
        _onTriggers();
        _onHat(_blockHatX ? 0 : hx, _blockHatY ? 0 : hy);
        _refreshMotionTimer();
        break;
      case 'key':
        if (!_focused) break;
        final m = call.arguments as Map;
        _onKey(m['code'] as int, m['down'] as bool);
        break;
    }
    return null;
  }

  // ---------------- sticks ----------------

  /// Radial deadzone + response curve. Returns a vector with length 0..1.
  static Point<double> _shape(double x, double y, double curve) {
    final mag = sqrt(x * x + y * y);
    if (mag < stickDeadzone) return const Point(0.0, 0.0);
    final norm = ((min(mag, 1.0) - stickDeadzone) / (1 - stickDeadzone));
    final shaped = pow(norm, curve).toDouble();
    return Point(x / mag * shaped, y / mag * shaped);
  }

  static bool _moving(double x, double y) =>
      x * x + y * y > stickDeadzone * stickDeadzone;

  void _refreshMotionTimer() {
    final moving = _active && _focused && mouseMode.value &&
        (_moving(_lx, _ly) || _moving(_rx, _ry));
    if (!moving) {
      _timer?.cancel();
      _timer = null;
      _scrollAccX = _scrollAccY = 0;
      return;
    }
    if (_timer == null) {
      _lastTick = _clock.elapsed;
      _timer = Timer.periodic(tick, (_) => _onTick());
    }
  }

  void _onTick() {
    if (!_active || !_focused || !mouseMode.value) {
      _refreshMotionTimer();
      return;
    }
    final now = _clock.elapsed;
    final dt = (now - _lastTick).inMicroseconds / 1e6;
    _lastTick = now;
    if (dt <= 0 || dt > 0.1) return;

    // Right stick -> cursor.
    final m = _shape(_rx, _ry, cursorCurve);
    if (m.x != 0 || m.y != 0) {
      final len = sqrt(m.x * m.x + m.y * m.y);
      var speed = minCursorSpeed + (maxCursorSpeed - minCursorSpeed) * len;
      if (_precision) speed *= precisionFactor;
      final scale = ffi.canvasModel.scale;
      final dx = m.x / len * speed * dt * scale;
      final dy = m.y / len * speed * dt * scale;
      if (_input.relativeMouseMode.value) {
        _input.sendMobileRelativeMouseMove(dx / scale, dy / scale);
      } else {
        // Same call RustDesk's on-screen joystick uses (screen pixels).
        _cursor.updatePan(Offset(dx, dy), Offset.zero, false);
      }
    }

    // Left stick -> wheel (linear feel is better for scrolling).
    final s = _shape(_lx, _ly, 1.6);
    _scrollAccX += -s.x * maxScrollTicksPerSec * dt;
    _scrollAccY += -s.y * maxScrollTicksPerSec * dt;
    final wx = _scrollAccX.truncate();
    final wy = _scrollAccY.truncate();
    if (s.x == 0) _scrollAccX = 0;
    if (s.y == 0) _scrollAccY = 0;
    if (wx != 0 || wy != 0) {
      _scrollAccX -= wx;
      _scrollAccY -= wy;
      _wheel(wx, wy);
    }
  }

  void _wheel(int x, int y) {
    if (!_input.keyboardPerm) return;
    bind.sessionSendMouse(
        sessionId: ffi.sessionId,
        msg: json.encode({'type': 'wheel', 'x': '$x', 'y': '$y'}));
  }

  // ---------------- triggers / mouse buttons ----------------

  void _onTriggers() {
    if (!_rtAxisDown && _rt > triggerDown) {
      _rtAxisDown = true;
    } else if (_rtAxisDown && _rt < triggerUp) {
      _rtAxisDown = false;
    }
    if (!_ltAxisDown && _lt > triggerDown) {
      _ltAxisDown = true;
    } else if (_ltAxisDown && _lt < triggerUp) {
      _ltAxisDown = false;
    }
    _syncButtons();
  }

  /// Triggers may arrive as an axis, a key (L2/R2) or both; either one holds the button.
  void _syncButtons() {
    final left = _rtAxisDown || _r2KeyDown;
    final right = _ltAxisDown || _l2KeyDown;
    if (left != _leftHeld) {
      _leftHeld = left;
      left ? _input.tapDown(MouseButtons.left) : _input.tapUp(MouseButtons.left);
    }
    if (right != _rightHeld) {
      _rightHeld = right;
      right
          ? _input.tapDown(MouseButtons.right)
          : _input.tapUp(MouseButtons.right);
    }
  }

  // ---------------- buttons ----------------

  void _onHat(int hx, int hy) {
    if (hx != _hatX) {
      if (_hatX != 0) _keyUp(_hatX < 0 ? _K.dpadLeft : _K.dpadRight);
      if (hx != 0) _keyDown(hx < 0 ? _K.dpadLeft : _K.dpadRight);
      _hatX = hx;
    }
    if (hy != _hatY) {
      if (_hatY != 0) _keyUp(_hatY < 0 ? _K.dpadUp : _K.dpadDown);
      if (hy != 0) _keyDown(hy < 0 ? _K.dpadUp : _K.dpadDown);
      _hatY = hy;
    }
  }

  void _onKey(int code, bool down) {
    if (code == _K.select || code == _K.start) {
      _onComboKey(code, down);
      return;
    }
    if (!mouseMode.value) return;
    down ? _keyDown(code) : _keyUp(code);
  }

  /// Keys that send a remote key and auto-repeat while held.
  static const Map<int, String> _repeatKeys = {
    _K.dpadUp: 'VK_UP',
    _K.dpadDown: 'VK_DOWN',
    _K.dpadLeft: 'VK_LEFT',
    _K.dpadRight: 'VK_RIGHT',
    _K.x: 'VK_BACK',
  };

  void _keyDown(int code) {
    final rk = _repeatKeys[code];
    if (rk != null) {
      _press(rk);
      _repeat[code]?.cancel();
      _repeat[code] = Timer(repeatDelay, () {
        _repeat[code] = Timer.periodic(repeatEvery, (_) => _press(rk));
      });
      return;
    }
    switch (code) {
      case _K.r2:
        _r2KeyDown = true;
        _syncButtons();
        break;
      case _K.l2:
        _l2KeyDown = true;
        _syncButtons();
        break;
      case _K.a:
      case _K.dpadCenter:
        _press('VK_RETURN');
        break;
      case _K.b:
        _bFiredEsc = false;
        _bTimer?.cancel();
        _bTimer = Timer(bHoldForEsc, () {
          _bFiredEsc = true;
          _press('VK_ESCAPE');
        });
        break;
      case _K.y:
        _yFiredClose = false;
        _yTimer?.cancel();
        _yTimer = Timer(yHoldToClose, () {
          _yFiredClose = true;
          onCloseKeyboard();
        });
        break;
      case _K.l1:
        _cycleMonitor(-1);
        break;
      case _K.r1:
        _cycleMonitor(1);
        break;
      case _K.l3:
        if (!_middleHeld) {
          _middleHeld = true;
          _input.tapDown(MouseButtons.wheel);
        }
        break;
      case _K.r3:
        _precision = !_precision;
        showToast(_precision ? 'Precise cursor ON' : 'Precise cursor OFF',
            timeout: const Duration(milliseconds: 900));
        break;
      case _K.back:
        // Swallowed on purpose: no accidental "leave session".
        break;
    }
  }

  void _keyUp(int code) {
    final t = _repeat.remove(code);
    if (t != null) {
      t.cancel();
      return;
    }
    switch (code) {
      case _K.r2:
        _r2KeyDown = false;
        _syncButtons();
        break;
      case _K.l2:
        _l2KeyDown = false;
        _syncButtons();
        break;
      case _K.l3:
        if (_middleHeld) {
          _middleHeld = false;
          _input.tapUp(MouseButtons.wheel);
        }
        break;
      case _K.b:
        if (_bTimer != null && !_bFiredEsc) {
          _ctrlKey('VK_Z'); // Undo
          onPadKeySent?.call('undo');
        }
        _bTimer?.cancel();
        _bTimer = null;
        break;
      case _K.y:
        if (_yTimer != null && !_yFiredClose) onOpenKeyboard();
        _yTimer?.cancel();
        _yTimer = null;
        break;
    }
  }

  void _press(String name) {
    _input.inputKey(name);
    if (name == 'VK_BACK' || name == 'VK_RETURN') onPadKeySent?.call(name);
  }

  void _ctrlKey(String name) {
    if (!_input.keyboardPerm) return;
    bind.sessionInputKey(
        sessionId: ffi.sessionId,
        name: name,
        down: false,
        press: true,
        alt: false,
        ctrl: true,
        shift: false,
        command: false);
  }

  // ---------------- view ----------------

  /// Fit the whole PC monitor into the visible part of the handheld's screen
  /// (double-tap the screen), so the toolbar doesn't hide the PC's taskbar.
  static void fitScreen(FFI ffi) {
    final canvas = ffi.canvasModel;
    final area = visibleArea?.call() ?? (Offset.zero & canvas.getSize());
    final w = canvas.getDisplayWidth(), h = canvas.getDisplayHeight();
    if (w <= 0 || h <= 0 || canvas.scale <= 0) return;
    if (area.width <= 0 || area.height <= 0) return;
    final fit = min(area.width / w, area.height / h);
    canvas.updateScale(fit / canvas.scale, area.center);
    // Centre the picture in the visible area.
    canvas.panX(area.left + (area.width - w * canvas.scale) / 2 - canvas.x);
    canvas.panY(area.top + (area.height - h * canvas.scale) / 2 - canvas.y);
  }

  void _altTab() {
    if (!_input.keyboardPerm) return;
    bind.sessionInputKey(
        sessionId: ffi.sessionId,
        name: 'VK_TAB',
        down: false,
        press: true,
        alt: true,
        ctrl: false,
        shift: false,
        command: false);
  }

  void _cycleMonitor(int dir) {
    final pi = ffi.ffiModel.pi;
    final n = pi.displays.length;
    if (n < 2) {
      showToast('Only one monitor',
          timeout: const Duration(milliseconds: 900));
      return;
    }
    final cur = pi.currentDisplay == kAllDisplayValue ? 0 : pi.currentDisplay;
    final next = (cur + dir + n) % n;
    openMonitorInTheSameTab(next, ffi, pi);
    showToast('Monitor ${next + 1} of $n',
        timeout: const Duration(milliseconds: 900));
  }
}
