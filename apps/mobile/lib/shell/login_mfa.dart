import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/protocol/mobile_client.dart' show Json, ProtocolException;
import 'account.dart';
import 'design.dart';

class LoginMfaPage extends StatefulWidget {
  const LoginMfaPage({
    super.key,
    required this.account,
    required this.challenge,
    required this.onLoginFailed,
  });

  final Account account;
  final Json challenge;
  final ValueChanged<String> onLoginFailed;

  @override
  State<LoginMfaPage> createState() => _LoginMfaState();
}

class _LoginMfaState extends State<LoginMfaPage> {
  final code = TextEditingController();
  Timer? cooldown;
  int remaining = 0;
  int generation = 0;
  bool remember = true, verifying = false, resending = false;
  String error = '', notice = '';

  bool get busy => verifying || resending;
  bool get valid => RegExp(r'^[0-9]{6}$').hasMatch(code.text);

  @override
  void initState() {
    super.initState();
    startCooldown(widget.challenge['retry_after'] as int);
  }

  @override
  void didUpdateWidget(LoginMfaPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.challenge['challenge_id'] !=
        widget.challenge['challenge_id']) {
      generation++;
      code.clear();
      error = notice = '';
      verifying = resending = false;
      startCooldown(widget.challenge['retry_after'] as int);
    }
  }

  void startCooldown(int seconds) {
    cooldown?.cancel();
    remaining = seconds;
    if (seconds <= 0) return;
    cooldown = Timer.periodic(const Duration(seconds: 1), (timer) {
      setState(() => remaining = (seconds - timer.tick).clamp(0, seconds));
      if (remaining == 0) timer.cancel();
    });
  }

  bool stillCurrent(Object? id) =>
      mounted && widget.account.loginChallenge?['challenge_id'] == id;

  Future<void> resend() async {
    if (busy || remaining > 0) return;
    final id = widget.challenge['challenge_id'];
    setState(() {
      resending = true;
      error = notice = '';
    });
    try {
      final result = await widget.account.resendLoginCode();
      if (!stillCurrent(id)) return;
      setState(() {
        code.clear();
        notice = '新验证码已发送';
        startCooldown(result['retry_after'] as int);
      });
    } catch (e) {
      if (stillCurrent(id)) {
        setState(() {
          error = switch (e) {
            ProtocolException(code: 'RATE_LIMITED') => '发送过于频繁，请稍后重试',
            ProtocolException(
              code: 'EXPIRED' || 'NOT_FOUND' || 'UNAUTHENTICATED',
            ) =>
              '本次登录验证已失效，请返回重新登录',
            _ => friendly(e),
          };
          if (e is ProtocolException && e.retryAfterMs != null) {
            startCooldown((e.retryAfterMs! / 1000).ceil());
          }
        });
      }
    } finally {
      if (stillCurrent(id)) setState(() => resending = false);
    }
  }

  Future<void> verify() async {
    if (busy) return;
    if (!valid) {
      setState(() => error = '请输入 6 位数字验证码');
      return;
    }
    final id = widget.challenge['challenge_id'];
    final attempt = generation;
    final account = widget.account;
    setState(() {
      verifying = true;
      error = notice = '';
    });
    try {
      await account.verifyLoginCode(code.text, rememberDevice: remember);
      if (attempt == generation && account.identity != null) {
        TextInput.finishAutofillContext();
      }
    } catch (e) {
      if (stillCurrent(id)) {
        setState(
          () => error = switch (e) {
            ProtocolException(
              code: 'UNAUTHENTICATED' || 'FORBIDDEN' || 'INVALID_MESSAGE',
            ) =>
              '验证码无效或已过期，请重新输入或重发',
            ProtocolException(code: 'EXPIRED' || 'NOT_FOUND') =>
              '本次登录验证已失效，请返回重新登录',
            ProtocolException(code: 'RATE_LIMITED') => '验证次数过多，请稍后重试',
            _ => friendly(e),
          },
        );
      } else if (mounted &&
          attempt == generation &&
          account.loginChallenge == null &&
          account.identity == null) {
        widget.onLoginFailed(
          account.notice.isEmpty ? friendly(e) : account.notice,
        );
      }
    } finally {
      if (stillCurrent(id)) setState(() => verifying = false);
    }
  }

  void back() {
    generation++;
    TextInput.finishAutofillContext(shouldSave: false);
    widget.account.cancelLoginChallenge();
  }

  @override
  void dispose() {
    cooldown?.cancel();
    code.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) back();
    },
    child: Scaffold(
      appBar: AppBar(
        leading: IconButton(
          tooltip: '返回登录',
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: back,
        ),
        title: const Text(
          '登录验证',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(22, 22, 22, 24),
              children: [
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Glyph(Icons.mark_email_unread_outlined, size: 54),
                ),
                const SizedBox(height: 20),
                const Text(
                  '验证你的邮箱',
                  style: TextStyle(
                    color: ink,
                    fontSize: 27,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -.8,
                  ),
                ),
                const SizedBox(height: 8),
                Text.rich(
                  TextSpan(
                    style: const TextStyle(
                      color: muted,
                      fontSize: 14,
                      height: 1.4,
                    ),
                    children: [
                      const TextSpan(text: '已将 6 位验证码发送至 '),
                      TextSpan(
                        text: widget.challenge['masked_email'] as String,
                        style: const TextStyle(
                          color: ink,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 22),
                Panel(
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: code,
                        enabled: !busy,
                        keyboardType: TextInputType.number,
                        textInputAction: TextInputAction.done,
                        autofillHints: const [AutofillHints.oneTimeCode],
                        enableSuggestions: false,
                        autocorrect: false,
                        inputFormatters: [
                          FilteringTextInputFormatter.digitsOnly,
                          LengthLimitingTextInputFormatter(6),
                        ],
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 4,
                        ),
                        decoration: const InputDecoration(
                          labelText: '登录验证码',
                          floatingLabelBehavior: FloatingLabelBehavior.always,
                        ),
                        onChanged: (_) => setState(() => error = ''),
                        onSubmitted: (_) => verify(),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          onPressed: busy || remaining > 0 ? null : resend,
                          child: Text(
                            resending
                                ? '正在发送…'
                                : remaining > 0
                                ? '$remaining 秒后重发'
                                : '重新发送验证码',
                          ),
                        ),
                      ),
                      CheckboxListTile(
                        value: remember,
                        onChanged: busy
                            ? null
                            : (value) =>
                                  setState(() => remember = value ?? false),
                        controlAffinity: ListTileControlAffinity.leading,
                        contentPadding: EdgeInsets.zero,
                        title: const Text('记住此设备'),
                      ),
                      if (error.isNotEmpty || notice.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2, bottom: 10),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              error.isEmpty ? notice : error,
                              style: TextStyle(
                                color: error.isEmpty ? success : accentInk,
                              ),
                            ),
                          ),
                        ),
                      const SizedBox(height: 6),
                      FilledButton(
                        onPressed: busy || !valid ? null : verify,
                        child: Text(verifying ? '正在验证…' : '验证并登录'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
