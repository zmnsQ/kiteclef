use super::FeatureContext;
#[cfg(any(target_os = "macos", windows))]
mod native;
#[cfg(any(target_os = "macos", windows))]
mod runtime;

pub(super) async fn run(ctx: FeatureContext) -> anyhow::Result<()> {
    #[cfg(any(target_os = "macos", windows))]
    {
        runtime::run(ctx).await
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        let mut ctx = ctx;
        while let Some(cmd) = ctx.commands.recv().await {
            let _ = cmd.reply.send(Err(anyhow::anyhow!(
                "CAPABILITY_UNAVAILABLE: 此平台不支持独立应用窗口"
            )));
        }
        Ok(())
    }
}
