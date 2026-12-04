//! Names never leave the endpoint without a signed account desktop/input grant.
//! Only display labels and slot numbers are shared, never hardware IDs or paths.
use super::*;
use rd_gamepad::runtime::Device;

pub(super) fn fixture_devices() -> Vec<Device> {
    [
        ("fixture-0", "Xbox Wireless Controller", "xbox"),
        ("fixture-1", "DualSense Wireless Controller", "playstation"),
    ]
    .into_iter()
    .map(|(id, name, family)| Device {
        id: id.into(),
        name: name.into(),
        family,
        usable: true,
    })
    .collect()
}
impl Lane {
    pub(super) fn labels(&self, disclose_ids: bool) -> Vec<Value> {
        self.directory.iter().enumerate().filter_map(|(slot,entry)|{
            let d=entry.as_ref()?;
            Some(json!({"slot":slot,"id":if disclose_ids {d.id.clone()}else{slot.to_string()},
                "name":d.name.chars().filter(|c|!c.is_control()).take(96).collect::<String>(),"family":d.family,"usable":d.usable}))
        }).collect()
    }
    fn available_bindings(&self) -> [Option<String>; 4] {
        std::array::from_fn(|i| {
            self.directory[i]
                .as_ref()
                .filter(|d| d.usable)
                .map(|d| d.id.clone())
        })
    }
    pub(super) async fn start_auto(
        &mut self,
        ctx: &FeatureContext,
        test: bool,
        tx: &mpsc::Sender<Event>,
    ) -> Result<()> {
        if !ctx.pad_reports || !permitted(ctx, Kind::Pad) {
            return Ok(());
        }
        self.policy_epoch = ctx.input_epoch.load(Ordering::Acquire);
        self.devices(ctx.host, test).await?;
        self.enable_auto_if_available(ctx, test, tx).await
    }

    pub(super) async fn enable_auto_if_available(
        &mut self,
        ctx: &FeatureContext,
        test: bool,
        tx: &mpsc::Sender<Event>,
    ) -> Result<()> {
        if !ctx.pad_reports || !self.authorized(ctx) {
            return Ok(());
        }
        if ctx.host && (self.sink_available != Some(true) || !*ctx.gamepad_auto.borrow()) {
            return Ok(());
        }
        self.automatic = true;
        self.options.allowed_slots = [true; 4];
        if !ctx.host {
            self.options.bindings = self.available_bindings();
        }
        self.local = Some(nonce());
        Session::announce(ctx, self).await?;
        self.reconcile(ctx, test, tx)
    }
    pub(super) async fn tick(&mut self, ctx: &FeatureContext, test: bool) -> Result<()> {
        if !ctx.pad_reports || !self.authorized(ctx) {
            return Ok(());
        }
        if !ctx.host {
            if !self.automatic && self.local.is_none() {
                return Ok(());
            }
            self.devices(false, test).await?;
            if self.automatic && self.local.is_some() {
                let bindings = self.available_bindings();
                if self.options.bindings != bindings {
                    if let Some(w) = &self.worker {
                        w.tx.try_send(Incoming::Bindings(bindings.clone()))?;
                    }
                    self.options.bindings = bindings;
                }
            }
        }
        let status = self.status(ctx.host, test, true);
        if let (Some(local), Some(remote)) = (self.local, self.remote) {
            let report = if ctx.host {
                json!({"sink":self.sink_available,"mapped":status["mapped"],"generations":status["slot_generations"]})
            } else {
                json!({"devices":self.labels(false)})
            };
            self.send_report(ctx, Some(local), Some(remote), report)
                .await?;
        } else if ctx.host {
            self.send_report(
                ctx,
                self.local,
                self.remote,
                json!({"sink":self.sink_available}),
            )
            .await?;
        }
        let change = json!([
            status["active"],
            status["enabled"],
            status["peer_enabled"],
            status["devices"],
            status["connected"],
            status["mapped"],
            status["sink_available"],
            status["error"]
        ]);
        if self.published.as_ref() != Some(&change) {
            self.published = Some(change);
            Session::notify(ctx, self, test);
        }
        Ok(())
    }
    async fn send_report(
        &mut self,
        ctx: &FeatureContext,
        local: Option<u64>,
        remote: Option<u64>,
        data: Value,
    ) -> Result<()> {
        let packet = json!({"pad_report":data,"sender":local,"receiver":remote});
        if self.last_report.as_ref() != Some(&packet) {
            ctx.pc.send_text(ctx.label, &packet.to_string()).await?;
            self.last_report = Some(packet);
        }
        Ok(())
    }
    pub(super) fn receive_report(&mut self, ctx: &FeatureContext, msg: &Value) -> Result<()> {
        if !ctx.pad_reports || !self.authorized(ctx) {
            return Ok(());
        }
        let report = &msg["pad_report"];
        if msg["sender"] != json!(self.remote) || msg["receiver"] != json!(self.local) {
            return Ok(());
        }
        if !ctx.host {
            if let Some(b) = report["sink"].as_bool() {
                self.sink_available = Some(b);
            }
            if self.local.is_some() && self.remote.is_some() {
                self.peer_generations =
                    serde_json::from_value(report["generations"].clone()).unwrap_or([0; 4]);
                self.peer_mapped = report
                    .get("mapped")
                    .and_then(|v| serde_json::from_value(v.clone()).ok());
            }
        } else if self.local.is_some() && self.remote.is_some() {
            let devices = report["devices"]
                .as_array()
                .context("invalid controller list")?;
            ensure!(devices.len() <= 4, "invalid controller count");
            let mut used = [false; 4];
            let mut labels = Vec::new();
            for d in devices {
                let slot = d["slot"]
                    .as_u64()
                    .filter(|v| *v < 4)
                    .context("invalid controller slot")? as usize;
                let name = d["name"].as_str().context("invalid controller label")?;
                let family = d["family"].as_str().context("invalid controller family")?;
                ensure!(
                    !used[slot]
                        && name.chars().count() <= 96
                        && !name.chars().any(char::is_control)
                        && matches!(family, "xbox" | "playstation" | "switch" | "generic"),
                    "invalid controller metadata"
                );
                used[slot] = true;
                labels.push(json!({"slot":slot,"id":slot.to_string(),"name":name,"family":family,"usable":d["usable"]==true}));
            }
            self.peer_devices = labels;
        }
        Ok(())
    }
}
