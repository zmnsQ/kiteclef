import 'package:flutter/services.dart'
    show
        TextInput,
        FilteringTextInputFormatter,
        LengthLimitingTextInputFormatter;
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';

class RegistrationForm extends StatefulWidget {
  const RegistrationForm({
    required this.controller,
    required this.initialEmail,
    required this.onBusy,
    required this.onCreated,
    required this.onBack,
    super.key,
  });
  final DeskController controller;
  final String initialEmail;
  final ValueChanged<bool> onBusy;
  final ValueChanged<String> onCreated;
  final VoidCallback onBack;

  @override
  State<RegistrationForm> createState() => _RegistrationFormState();
}

class _RegistrationFormState extends State<RegistrationForm> {
  final form = GlobalKey<FormState>();
  late final email = TextEditingController(text: widget.initialEmail);
  final password = TextEditingController();
  final invite = TextEditingController();
  final code = TextEditingController();
  bool submitting = false;
  bool? requiresCode;
  bool policyFailed = false, openRegistration = false;
  String? sentTo;
  late String address;
  int addressRevision = 0;
  String? error;
  bool showPassword = false;

  @override
  void initState() {
    super.initState();
    address = email.text.trim().toLowerCase();
    readPolicy();
  }

  Future<void> readPolicy() async {
    if (policyFailed) setState(() => policyFailed = false);
    try {
      final policy = await widget.controller.registrationPolicy();
      if (mounted) {
        setState(() {
          requiresCode = policy.requiresCode;
          openRegistration = policy.open;
        });
      }
    } catch (_) {
      if (mounted) setState(() => policyFailed = true);
    }
  }

  void changeEmail(String value) {
    final next = value.trim().toLowerCase();
    if (next == address) return;
    setState(() {
      address = next;
      addressRevision++;
      sentTo = null;
      error = null;
      code.clear();
    });
  }

  String? validateEmail(String? value) {
    final address = (value ?? '').trim();
    return address.length <= 254 &&
            RegExp(r'^[^\s@]+@[^\s@]+$').hasMatch(address)
        ? null
        : '请输入有效邮箱';
  }

  String? validateInvite(String? value) =>
      (value ?? '').trim().runes.length <= 128 ? null : '邀请码长度不能超过 128 个字符';

  Future<void> sendCode() async {
    if (submitting || requiresCode != true) return;
    final invalid = validateEmail(email.text) ?? validateInvite(invite.text);
    if (invalid != null) {
      setState(() => error = invalid);
      return;
    }
    final revision = addressRevision;
    setState(() {
      error = null;
      sentTo = null;
    });
    try {
      await widget.controller.requestRegistrationEmailCode(
        email.text,
        invite.text,
      );
      if (mounted && revision == addressRevision) {
        setState(() => sentTo = email.text.trim());
      }
    } catch (e) {
      if (mounted && revision == addressRevision) {
        setState(
          () => error = switch (e) {
            RpcFailure(code: 'FORBIDDEN') => '无法发送验证码，请检查邀请码或联系服务器管理员。',
            RpcFailure(code: 'RATE_LIMITED') => '验证码请求过于频繁，请稍后重试。',
            RpcFailure(code: 'INVALID_MESSAGE') => '请检查邮箱和邀请码。',
            _ => '邮件服务暂不可用，请稍后重试。',
          },
        );
      }
    }
  }

  @override
  void dispose() {
    email.dispose();
    password.dispose();
    invite.dispose();
    code.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    if (submitting || requiresCode == null || !form.currentState!.validate()) {
      return;
    }
    final address = email.text.trim();
    setState(() {
      submitting = true;
      error = null;
    });
    widget.onBusy(true);
    try {
      await widget.controller.registerAccount(
        address,
        password.text,
        invite.text.trim(),
        emailCode: requiresCode == true ? code.text : null,
      );
      if (mounted) {
        TextInput.finishAutofillContext();
        widget.onCreated(address);
      }
    } catch (e) {
      if (!mounted) return;
      widget.onBusy(false);
      setState(() {
        submitting = false;
        error = switch (e) {
          RpcFailure(code: 'FORBIDDEN') when requiresCode == true =>
            '验证码无效或已过期，请检查验证码和邀请码后重试。',
          RpcFailure(code: 'FORBIDDEN') => '服务器未开放注册，或需要有效的邀请码。',
          RpcFailure(code: 'CONFLICT') => '该邮箱已注册，可返回登录。',
          RpcFailure(code: 'RATE_LIMITED') => '注册请求过于频繁，请稍后再试。',
          RpcFailure(code: 'INVALID_MESSAGE') => '请检查邮箱、密码和邀请码。',
          _ => '无法完成注册，请检查服务器地址及网络后重试。',
        };
      });
    }
  }

  @override
  Widget build(BuildContext context) => Form(
    key: form,
    child: AutofillGroup(
      onDisposeAction: AutofillContextAction.cancel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Field(
            '邮箱',
            TextFormField(
              key: const Key('register-email'),
              controller: email,
              enableSuggestions: false,
              autocorrect: false,
              autofocus: true,
              enabled: !submitting,
              autofillHints: const [AutofillHints.email],
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
              onChanged: changeEmail,
              decoration: const InputDecoration(hintText: 'name@example.com'),
              validator: validateEmail,
            ),
          ),
          Field(
            '密码',
            TextFormField(
              key: const Key('register-password'),
              controller: password,
              enableSuggestions: false,
              autocorrect: false,
              enabled: !submitting,
              obscureText: !showPassword,
              textInputAction: TextInputAction.next,
              autofillHints: const [AutofillHints.newPassword],
              decoration: InputDecoration(
                hintText: '至少 12 个字符',
                suffixIcon: IconButton(
                  tooltip: showPassword ? '隐藏密码' : '显示密码',
                  icon: Icon(
                    showPassword
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: 18,
                  ),
                  onPressed: submitting
                      ? null
                      : () => setState(() => showPassword = !showPassword),
                ),
              ),
              validator: (v) {
                final count = (v ?? '').runes.length;
                return count >= 12 && count <= 256 ? null : '密码需为 12 至 256 个字符';
              },
            ),
          ),
          if (requiresCode != null && !openRegistration)
            Field(
              '邀请码',
              TextFormField(
                key: const Key('register-invite'),
                controller: invite,
                decoration: const InputDecoration(hintText: '服务器要求邀请码时填写'),
                enabled: !submitting,
                validator: validateInvite,
                textInputAction: requiresCode == true
                    ? TextInputAction.next
                    : TextInputAction.done,
                onFieldSubmitted: requiresCode == true ? null : (_) => submit(),
              ),
            ),
          if (requiresCode == true) ...[
            Field(
              '邮箱验证码',
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextFormField(
                      key: const Key('register-email-code'),
                      controller: code,
                      enabled: !submitting,
                      keyboardType: TextInputType.number,
                      textInputAction: TextInputAction.done,
                      autofillHints: const [AutofillHints.oneTimeCode],
                      inputFormatters: [
                        FilteringTextInputFormatter.digitsOnly,
                        LengthLimitingTextInputFormatter(6),
                      ],
                      decoration: const InputDecoration(hintText: '六位验证码'),
                      validator: (v) => RegExp(r'^[0-9]{6}$').hasMatch(v ?? '')
                          ? null
                          : '请输入六位验证码',
                      onFieldSubmitted: (_) => submit(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ValueListenableBuilder<int>(
                    valueListenable: widget.controller.registrationMailChanges,
                    builder: (_, _, _) {
                      final seconds = widget.controller
                          .registrationMailCooldown(address);
                      final pending = widget.controller
                          .requestingRegistrationMail(address);
                      return OutlinedButton(
                        key: const Key('send-registration-code'),
                        onPressed: submitting || pending || seconds > 0
                            ? null
                            : sendCode,
                        child: Text(
                          pending
                              ? '发送中…'
                              : seconds > 0
                              ? '${seconds}s 后重发'
                              : '获取验证码',
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
            if (sentTo != null && error == null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    '验证码已发送至 $sentTo',
                    style: const TextStyle(color: muted),
                  ),
                ),
              ),
          ],
          if (requiresCode == null)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(policyFailed ? '无法读取注册设置，请检查连接后重试。' : '正在读取注册设置…'),
                if (policyFailed)
                  TextButton(onPressed: readPolicy, child: const Text('重新检查')),
              ],
            ),
          if (error != null)
            Semantics(
              liveRegion: true,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(error!, style: const TextStyle(color: danger)),
              ),
            ),
          SizedBox(
            height: 44,
            child: FilledButton(
              key: const Key('submit-registration'),
              onPressed: submitting || requiresCode == null ? null : submit,
              child: Text(submitting ? '正在创建…' : '创建账号'),
            ),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: submitting ? null : widget.onBack,
              child: const Text('返回登录'),
            ),
          ),
        ],
      ),
    ),
  );
}
