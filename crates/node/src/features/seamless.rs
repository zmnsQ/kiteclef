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

pub(crate) async fn local_background_apps() -> anyhow::Result<serde_json::Value> {
    #[cfg(target_os = "macos")]
    {
        tokio::task::spawn_blocking(native::background_apps).await?
    }
    #[cfg(not(target_os = "macos"))]
    {
        Ok(
            serde_json::json!({"apps":[],"background_actions":{"supported":false,"accessibility":false}}),
        )
    }
}

#[cfg(target_os = "macos")]
mod badge;
