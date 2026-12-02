import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';

class RegistrationDialog extends StatefulWidget {
  const RegistrationDialog(
    this.controller, {
    required this.initialEmail,
    super.key,
  });
  final DeskController controller;
  final String initialEmail;

  @override
  State<RegistrationDialog> createState() => _RegistrationDialogState();
}

class _RegistrationDialogState extends State<RegistrationDialog> {
  final form = GlobalKey<FormState>();
  late final email = TextEditingController(text: widget.initialEmail);
  final password = TextEditingController();
  final invite = TextEditingController();
  bool submitting = false;
  String? error;

  @override
  void dispose() {
    email.dispose();
    password.dispose();
    invite.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    if (submitting || !form.currentState!.validate()) return;
    final address = email.text.trim();
    setState(() {
      submitting = true;
      error = null;
    });
    try {
      await widget.controller.registerAccount(
        address,
        password.text,
        invite.text.trim(),
      );
      if (mounted) Navigator.pop(context, address);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        submitting = false;
        error = switch (e) {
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
  Widget build(BuildContext context) => PopScope(
    canPop: !submitting,
    child: AlertDialog(
      title: const Text('创建账号'),
      scrollable: true,
      content: SizedBox(
        width: 345,
        child: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Field(
                '邮箱',
                TextFormField(
                  key: const Key('register-email'),
                  controller: email,
                  enabled: !submitting,
                  autofillHints: const [AutofillHints.email],
                  keyboardType: TextInputType.emailAddress,
                  validator: (v) {
                    final address = (v ?? '').trim();
                    return address.length <= 254 &&
                            RegExp(r'^[^\s@]+@[^\s@]+$').hasMatch(address)
                        ? null
                        : '请输入有效邮箱';
                  },
                ),
              ),
              Field(
                '密码',
                TextFormField(
                  key: const Key('register-password'),
                  controller: password,
                  enabled: !submitting,
                  obscureText: true,
                  autofillHints: const [AutofillHints.newPassword],
                  decoration: const InputDecoration(hintText: '至少 12 个字符'),
                  validator: (v) {
                    final count = (v ?? '').runes.length;
                    return count >= 12 && count <= 256
                        ? null
                        : '密码需为 12 至 256 个字符';
                  },
                ),
              ),
              Field(
                '邀请码',
                TextFormField(
                  key: const Key('register-invite'),
                  controller: invite,
                  decoration: const InputDecoration(hintText: '服务器要求邀请码时填写'),
                  enabled: !submitting,
                  validator: (v) => (v ?? '').trim().runes.length <= 128
                      ? null
                      : '邀请码长度不能超过 128 个字符',
                  onFieldSubmitted: (_) => submit(),
                ),
              ),
              if (error != null)
                Text(error!, style: const TextStyle(color: danger)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: submitting ? null : () => Navigator.pop(context),
          child: const Text('返回登录'),
        ),
        FilledButton(
          key: const Key('submit-registration'),
          onPressed: submitting ? null : submit,
          child: Text(submitting ? '正在创建…' : '创建账号'),
        ),
      ],
    ),
  );
}
