//! Historical energy and swap-cost aggregates. Missing measurements stay visible.
use chrono::{DateTime, Datelike, Duration, FixedOffset, NaiveDate, Utc};
use serde::Serialize;
use std::collections::{BTreeMap, HashMap};

use crate::models::{SwapEvent, VehicleChargingSample};

#[derive(Debug, Serialize)]
pub struct EnergyStats {
    pub from: DateTime<Utc>,
    pub to: DateTime<Utc>,
    pub swap_count: usize,
    pub swap_electricity_fee_cny_known: f64,
    pub swap_service_fee_cny_known: f64,
    pub swap_total_fee_cny_known: f64,
    pub coupon_discount_cny_known: f64,
    pub actual_paid_cny_known: f64,
    pub fee_breakdown_covered_count: usize,
    pub paid_amount_covered_count: usize,
    pub swap_energy_kwh_known: f64,
    pub swap_energy_covered_count: usize,
    pub swap_price_analysis: SwapPriceAnalysis,
    pub charging_energy_kwh_estimated: Option<f64>,
    pub charging_energy_kwh_from_power: f64,
    pub charging_energy_kwh_from_soc: f64,
    pub charging_segments_from_power: usize,
    pub charging_segments_from_soc: usize,
    pub charging_segments_uncovered: usize,
    pub charging_sample_count: usize,
    pub total_energy_kwh_known: f64,
    pub swap_energy_share_percent_of_known: Option<f64>,
    pub charging_energy_share_percent_of_known: Option<f64>,
    pub energy_coverage_complete: bool,
    pub current_month_swap_count: i64,
    pub current_month_timezone: &'static str,
}

/// All ratios use the same settled, exact-energy cohort. Never divide independently
/// covered fee and energy totals, or treat an unknown price as a free swap.
#[derive(Debug, Serialize)]
pub struct SwapPriceAnalysis {
    pub summary: SwapPriceSummary,
    pub granularity: &'static str,
    pub timezone: &'static str,
    pub trend: Vec<SwapPriceBucket>,
    pub unlinked_record_count: usize,
}

#[derive(Debug, Serialize)]
pub struct SwapPriceSummary {
    pub order_count: usize,
    pub matched_order_count: usize,
    pub energy_kwh: f64,
    pub gross_cny: f64,
    pub paid_cny: f64,
    pub coupon_cny: f64,
    pub gross_cny_per_kwh: Option<f64>,
    pub paid_cny_per_kwh: Option<f64>,
    pub saved_cny_per_kwh: Option<f64>,
}

#[derive(Debug, Serialize)]
pub struct SwapPriceBucket {
    pub period_start: NaiveDate,
    pub summary: SwapPriceSummary,
}

#[derive(Default)]
struct SwapPriceAccumulator {
    orders: usize,
    matched: usize,
    energy: f64,
    gross: f64,
    paid: f64,
    coupon: f64,
}

impl SwapPriceAccumulator {
    fn observe(&mut self, swap: &SwapEvent) {
        self.orders += 1;
        let Some((energy, gross, paid, coupon)) = comparable_swap_price(swap) else {
            return;
        };
        self.matched += 1;
        self.energy += energy;
        self.gross += gross;
        self.paid += paid;
        self.coupon += coupon;
    }

    fn finish(self) -> SwapPriceSummary {
        let rate = |amount: f64| {
            (self.matched > 0 && self.energy > 0.0)
                .then(|| (amount / self.energy * 10_000.0).round() / 10_000.0)
        };
        SwapPriceSummary {
            order_count: self.orders,
            matched_order_count: self.matched,
            energy_kwh: rounded(self.energy),
            gross_cny: rounded(self.gross),
            paid_cny: rounded(self.paid),
            coupon_cny: rounded(self.coupon),
            gross_cny_per_kwh: rate(self.gross),
            paid_cny_per_kwh: rate(self.paid),
            saved_cny_per_kwh: rate(self.coupon),
        }
    }
}

/// The list API can carry the *pre*-discount amount in priceCash. Only accept
/// the reported net amount if it reconciles to identifiable original fees less
/// coupon deductions and the order explicitly reports payment as settled.
fn comparable_swap_price(swap: &SwapEvent) -> Option<(f64, f64, f64, f64)> {
    let status = swap.order_status_name.as_deref().unwrap_or_default();
    // Refunds and cancellations always win over a cached receipt. An explicit
    // unpaid flag must never be counted merely because the list says "已支付".
    if ["待支付", "未支付", "退款", "取消"]
        .iter()
        .any(|s| status.contains(s))
        || swap.price_currency.as_deref() != Some("CNY")
    {
        return None;
    }
    let energy = swap
        .exact_energy_kwh
        .filter(|v| v.is_finite() && *v > 0.0)?;
    if let Some(receipt) = &swap.receipt {
        match receipt.is_paid {
            Some(false) => return None,
            Some(true) => {
                let gross = receipt.origin_price_cny?;
                let paid = receipt.actual_price_cny?;
                let electricity = receipt.origin_electricity_fee_cny;
                let service = receipt.origin_service_fee_cny;
                let ec = receipt.coupon_electricity_discount_cny;
                let sc = receipt.coupon_service_discount_cny;
                let coupon = ec.unwrap_or(0.0) + sc.unwrap_or(0.0);
                let money = |v: f64| v.is_finite() && v >= 0.0;
                let equal = |a: f64, b: f64| (a - b).abs() < 0.005;
                if ![Some(gross), Some(paid), electricity, service, ec, sc]
                    .into_iter()
                    .flatten()
                    .all(money)
                    || !equal(gross - paid, coupon)
                    || electricity
                        .zip(service)
                        .is_some_and(|(e, s)| !equal(e + s, gross))
                    || electricity.zip(ec).is_some_and(|(e, c)| c > e + 0.004)
                    || service.zip(sc).is_some_and(|(s, c)| c > s + 0.004)
                {
                    return None;
                }
                return Some((energy, gross, paid, coupon));
            }
            None => {}
        }
    }
    if !(status.contains("已支付") || status.contains("支付完成")) {
        return None;
    }
    let paid = swap.price_amount.filter(|v| v.is_finite() && *v >= 0.0)?;
    let mut gross = 0.0;
    let mut coupon = 0.0;
    let mut has_fee = false;
    for item in &swap.payment_items {
        if !item.amount.is_finite() {
            return None;
        }
        if item.amount < 0.0 && (item.name.contains("券") || item.name.contains("优惠")) {
            coupon += -item.amount;
        } else if item.amount >= 0.0
            && (item.name.contains("电费") || item.name.contains("服务费"))
            && !item.name.contains("券")
            && !item.name.contains("优惠")
        {
            has_fee = true;
            gross += item.amount;
        } else {
            // Other payment lines are ambiguous; don't invent a coupon discount.
            return None;
        }
    }
    if !has_fee || coupon > gross + 0.005 || (gross - coupon - paid).abs() > 0.011 {
        return None;
    }
    Some((energy, gross, paid, coupon))
}

pub fn swap_price_analysis(
    from: DateTime<Utc>,
    to: DateTime<Utc>,
    swaps: &[SwapEvent],
) -> SwapPriceAnalysis {
    let china = FixedOffset::east_opt(8 * 3600).expect("valid China offset");
    let days = (to - from).num_days();
    let granularity = if days <= 45 {
        "day"
    } else if days <= 180 {
        "week"
    } else {
        "month"
    };
    // One observation per order, preferring the most recently updated receipt.
    let mut by_order: BTreeMap<&str, &SwapEvent> = BTreeMap::new();
    let mut unlinked_record_count = 0;
    for swap in swaps {
        if swap.status != "confirmed" || swap.occurred_at < from || swap.occurred_at >= to {
            continue;
        }
        let Some(order) = swap
            .order_no
            .as_deref()
            .filter(|order| !order.trim().is_empty())
        else {
            unlinked_record_count += 1;
            continue;
        };
        by_order
            .entry(order)
            .and_modify(|previous| {
                if (swap.updated_at, &swap.id) > (previous.updated_at, &previous.id) {
                    *previous = swap;
                }
            })
            .or_insert(swap);
    }
    let mut summary = SwapPriceAccumulator::default();
    let mut buckets = BTreeMap::<NaiveDate, SwapPriceAccumulator>::new();
    for swap in by_order.values() {
        summary.observe(swap);
        let local_day = swap.occurred_at.with_timezone(&china).date_naive();
        let period_start = match granularity {
            "day" => local_day,
            "week" => {
                local_day - Duration::days(i64::from(local_day.weekday().num_days_from_monday()))
            }
            _ => local_day.with_day(1).expect("first day of month"),
        };
        buckets.entry(period_start).or_default().observe(swap);
    }
    SwapPriceAnalysis {
        summary: summary.finish(),
        granularity,
        timezone: "Asia/Shanghai",
        trend: buckets
            .into_iter()
            .map(|(period_start, values)| SwapPriceBucket {
                period_start,
                summary: values.finish(),
            })
            .collect(),
        unlinked_record_count,
    }
}

#[derive(Debug, Clone)]
pub struct SwapBatteryCapacity {
    pub occurred_at: DateTime<Utc>,
    pub capacity_kwh: Option<f64>,
}

#[derive(Default)]
pub struct ChargingEstimate {
    power_kwh: f64,
    soc_kwh: f64,
    power_segments: usize,
    soc_segments: usize,
    uncovered_segments: usize,
    sample_count: usize,
}

impl ChargingEstimate {
    fn known_kwh(&self) -> Option<f64> {
        (self.power_segments + self.soc_segments > 0).then_some(self.power_kwh + self.soc_kwh)
    }
}

pub struct ChargingAccumulator {
    from: DateTime<Utc>,
    to: DateTime<Utc>,
    capacities: Vec<SwapBatteryCapacity>,
    last_by_vehicle: HashMap<String, VehicleChargingSample>,
    estimate: ChargingEstimate,
}

impl ChargingAccumulator {
    pub fn new(
        from: DateTime<Utc>,
        to: DateTime<Utc>,
        capacities: Vec<SwapBatteryCapacity>,
    ) -> Self {
        Self {
            from,
            to,
            capacities,
            last_by_vehicle: HashMap::new(),
            estimate: ChargingEstimate::default(),
        }
    }

    pub fn observe(&mut self, sample: VehicleChargingSample) {
        self.estimate.sample_count += 1;
        if let Some(previous) = self.last_by_vehicle.get(&sample.vehicle_id) {
            accumulate_pair(
                &mut self.estimate,
                previous,
                &sample,
                &self.capacities,
                self.from,
                self.to,
            );
        }
        self.last_by_vehicle
            .insert(sample.vehicle_id.clone(), sample);
    }

    pub fn finish(self) -> ChargingEstimate {
        self.estimate
    }
}

/// Integrate measured charging power with the trapezoidal rule. Samples may be
/// in either order. Gaps over 15 minutes and non-charging samples are excluded.
pub fn integrated_charging_power_kwh(samples: &[VehicleChargingSample]) -> Option<f64> {
    let mut ordered = samples.iter().collect::<Vec<_>>();
    ordered.sort_by_key(|sample| sample.sampled_at);
    let mut energy_kwh = 0.0;
    let mut segments = 0usize;
    for pair in ordered.windows(2) {
        let (a, b) = (pair[0], pair[1]);
        if a.vehicle_id != b.vehicle_id || a.charge_state != 1 || b.charge_state != 1 {
            continue;
        }
        let seconds = (b.sampled_at - a.sampled_at).num_milliseconds() as f64 / 1_000.0;
        if !(0.0..=900.0).contains(&seconds) || seconds == 0.0 {
            continue;
        }
        let (Some(pa), Some(pb)) = (a.charging_power, b.charging_power) else {
            continue;
        };
        if !pa.is_finite() || !pb.is_finite() || pa < 0.0 || pb < 0.0 {
            continue;
        }
        energy_kwh += (pa + pb) / 2.0 * seconds / 3_600_000.0;
        segments += 1;
    }
    (segments > 0).then_some(rounded(energy_kwh))
}

fn rounded(value: f64) -> f64 {
    (value * 100.0).round() / 100.0
}

/// Integrate positive sampled power in watts over intervals no longer than 15 minutes.
/// Segment endpoints are linearly interpolated when a query boundary falls between samples.
#[cfg(test)]
fn estimated_charging_kwh(
    samples: &[VehicleChargingSample],
    capacities: &[SwapBatteryCapacity],
    from: DateTime<Utc>,
    to: DateTime<Utc>,
) -> ChargingEstimate {
    let mut accumulator = ChargingAccumulator::new(from, to, capacities.to_vec());
    for sample in samples {
        accumulator.observe(sample.clone());
    }
    accumulator.finish()
}

fn accumulate_pair(
    result: &mut ChargingEstimate,
    a: &VehicleChargingSample,
    b: &VehicleChargingSample,
    capacities: &[SwapBatteryCapacity],
    from: DateTime<Utc>,
    to: DateTime<Utc>,
) {
    if a.charge_state != 1 || b.charge_state != 1 {
        return;
    }
    let dt = (b.sampled_at - a.sampled_at).num_milliseconds() as f64 / 1000.0;
    if dt <= 0.0 {
        return;
    }
    let start = a.sampled_at.max(from);
    let end = b.sampled_at.min(to);
    if end <= start {
        return;
    }
    if dt > 900.0 {
        result.uncovered_segments += 1;
        return;
    }
    let t0 = (start - a.sampled_at).num_milliseconds() as f64 / 1000.0 / dt;
    let t1 = (end - a.sampled_at).num_milliseconds() as f64 / 1000.0 / dt;
    if let (Some(pa), Some(pb)) = (a.charging_power, b.charging_power)
        && pa.is_finite()
        && pb.is_finite()
        && pa >= 0.0
        && pb >= 0.0
    {
        let p0 = pa + (pb - pa) * t0;
        let p1 = pa + (pb - pa) * t1;
        result.power_kwh +=
            (p0 + p1) / 2.0 * (end - start).num_milliseconds() as f64 / 3_600_000_000.0;
        result.power_segments += 1;
        return;
    }
    let capacity_index = capacities.partition_point(|event| event.occurred_at <= a.sampled_at);
    let capacity = capacity_index
        .checked_sub(1)
        .and_then(|index| capacities.get(index))
        .filter(|_| {
            capacities
                .get(capacity_index)
                .is_none_or(|event| event.occurred_at > b.sampled_at)
        })
        .and_then(|event| event.capacity_kwh)
        .filter(|value| value.is_finite() && (50.0..=120.0).contains(value));
    if let (Some(capacity), Some(soc_a), Some(soc_b)) = (capacity, a.soc, b.soc)
        && soc_a.is_finite()
        && soc_b.is_finite()
        && (0.0..=100.0).contains(&soc_a)
        && (0.0..=100.0).contains(&soc_b)
        && soc_b >= soc_a
    {
        result.soc_kwh += capacity * (soc_b - soc_a) * (t1 - t0) / 100.0;
        result.soc_segments += 1;
    } else {
        result.uncovered_segments += 1;
    }
}

pub fn calculate(
    from: DateTime<Utc>,
    to: DateTime<Utc>,
    swaps: &[SwapEvent],
    charging: &ChargingEstimate,
    current_month_swap_count: i64,
) -> EnergyStats {
    let mut electricity = 0.0;
    let mut service = 0.0;
    let mut coupon = 0.0;
    let mut paid = 0.0;
    let mut swap_kwh = 0.0;
    let mut fee_covered = 0;
    let mut paid_covered = 0;
    let mut energy_covered = 0;
    for swap in swaps {
        if let Some(amount) = swap.price_amount.filter(|v| v.is_finite()) {
            paid += amount;
            paid_covered += 1;
        }
        if !swap.payment_items.is_empty() {
            fee_covered += 1;
            for item in &swap.payment_items {
                if !item.amount.is_finite() {
                    continue;
                }
                if item.amount < 0.0 && (item.name.contains("优惠") || item.name.contains("券"))
                {
                    coupon += -item.amount;
                } else if item.name.contains("服务费") {
                    service += item.amount;
                } else if item.name.contains("电费") {
                    electricity += item.amount;
                }
            }
        }
        if let Some(kwh) = swap.exact_energy_kwh.filter(|v| v.is_finite() && *v >= 0.0) {
            swap_kwh += kwh;
            energy_covered += 1;
        }
    }
    let charging_known = charging.known_kwh();
    let total = swap_kwh + charging_known.unwrap_or(0.0);
    let energy_coverage_complete = charging_known.is_some()
        && charging.uncovered_segments == 0
        && energy_covered == swaps.len();
    let share = (total > 0.0).then_some(swap_kwh / total * 100.0);
    EnergyStats {
        from,
        to,
        swap_count: swaps.len(),
        swap_electricity_fee_cny_known: rounded(electricity),
        swap_service_fee_cny_known: rounded(service),
        swap_total_fee_cny_known: rounded(electricity + service),
        coupon_discount_cny_known: rounded(coupon),
        actual_paid_cny_known: rounded(paid),
        fee_breakdown_covered_count: fee_covered,
        paid_amount_covered_count: paid_covered,
        swap_energy_kwh_known: rounded(swap_kwh),
        swap_energy_covered_count: energy_covered,
        swap_price_analysis: swap_price_analysis(from, to, swaps),
        charging_energy_kwh_estimated: charging_known.map(rounded),
        charging_energy_kwh_from_power: rounded(charging.power_kwh),
        charging_energy_kwh_from_soc: rounded(charging.soc_kwh),
        charging_segments_from_power: charging.power_segments,
        charging_segments_from_soc: charging.soc_segments,
        charging_segments_uncovered: charging.uncovered_segments,
        charging_sample_count: charging.sample_count,
        total_energy_kwh_known: rounded(total),
        swap_energy_share_percent_of_known: share.map(rounded),
        charging_energy_share_percent_of_known: share.map(|value| rounded(100.0 - value)),
        energy_coverage_complete,
        current_month_swap_count,
        current_month_timezone: "Asia/Shanghai",
    }
}

pub fn charging_sample_window(
    from: DateTime<Utc>,
    to: DateTime<Utc>,
) -> (DateTime<Utc>, DateTime<Utc>) {
    (from - Duration::minutes(15), to + Duration::minutes(15))
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    fn sample(minute: u32, power: f64) -> VehicleChargingSample {
        VehicleChargingSample {
            vehicle_id: "v1".into(),
            sampled_at: Utc.with_ymd_and_hms(2026, 10, 1, 0, minute, 0).unwrap(),
            soc: None,
            charge_state: 1,
            charging_current: None,
            charging_power: Some(power),
            charging_voltage: None,
        }
    }

    fn swap_fixture(
        id: &str,
        at: DateTime<Utc>,
        energy: Option<f64>,
        gross: f64,
        coupon: f64,
    ) -> SwapEvent {
        use crate::models::SwapPaymentItem;
        let mut payment_items = vec![SwapPaymentItem {
            name: "电费".into(),
            amount: gross,
            payment_type: None,
        }];
        if coupon > 0.0 {
            payment_items.push(SwapPaymentItem {
                name: "换电服务费优惠券".into(),
                amount: -coupon,
                payment_type: None,
            });
        }
        SwapEvent {
            id: id.into(),
            status: "confirmed".into(),
            occurred_at: at,
            station_key: None,
            station_name: None,
            station_address: None,
            order_no: Some(id.into()),
            order_status_name: Some("换电已完成，已支付".into()),
            price_amount: Some(gross - coupon),
            price_currency: Some("CNY".into()),
            price_description: None,
            payment_items,
            receipt: None,
            exact_energy_kwh: energy,
            estimated_energy_kwh: Some(20.0),
            energy_source: "order".into(),
            outgoing_battery_id: None,
            outgoing_production_date: None,
            outgoing_capacity_kwh: None,
            outgoing_soc_percent: None,
            incoming_battery_id: None,
            incoming_production_date: None,
            incoming_capacity_kwh: None,
            incoming_soc_percent: None,
            battery_source: "unknown".into(),
            confidence: "confirmed".into(),
            evidence: None,
            created_at: at,
            updated_at: at,
        }
    }

    #[test]
    fn swap_price_uses_same_weighted_cohort_and_local_day() {
        let from = Utc.with_ymd_and_hms(2026, 12, 27, 16, 0, 0).unwrap();
        let to = from + Duration::days(2);
        let a = swap_fixture("a", from, Some(10.0), 20.0, 10.0);
        let b = swap_fixture("b", from + Duration::hours(3), Some(40.0), 40.0, 0.0);
        let c = swap_fixture("c", from + Duration::days(1), Some(20.0), 20.0, 20.0);
        let missing = swap_fixture("missing", from, None, 90.0, 0.0);
        let mut unpaid = swap_fixture("unpaid", from, Some(50.0), 50.0, 0.0);
        unpaid.order_status_name = Some("换电已完成，待支付".into());
        let mut mismatch = swap_fixture("mismatch", from, Some(30.0), 35.0, 5.0);
        mismatch.price_amount = Some(35.0);
        let zero = swap_fixture("zero", from, Some(0.0), 10.0, 0.0);
        let mut unlinked = swap_fixture("unlinked", from, Some(1.0), 1.0, 0.0);
        unlinked.order_no = None;
        let mut candidate = swap_fixture("candidate", from, Some(10.0), 20.0, 0.0);
        candidate.status = "observed_candidate".into();
        let outside = swap_fixture("outside", to, Some(10.0), 10.0, 0.0);
        let mut old_a = a.clone();
        old_a.id = "duplicate".into();
        old_a.updated_at -= Duration::seconds(1);
        old_a.price_amount = Some(999.0);
        let result = swap_price_analysis(
            from,
            to,
            &[
                a, b, c, missing, unpaid, mismatch, zero, unlinked, candidate, outside, old_a,
            ],
        );
        let s = result.summary;
        assert_eq!(s.order_count, 7);
        assert_eq!(s.matched_order_count, 3);
        assert_eq!(s.energy_kwh, 70.0);
        assert_eq!(s.gross_cny, 80.0);
        assert_eq!(s.paid_cny, 50.0);
        assert_eq!(s.coupon_cny, 30.0);
        assert_eq!(s.gross_cny_per_kwh, Some(1.1429));
        assert_eq!(s.paid_cny_per_kwh, Some(0.7143));
        assert_eq!(s.saved_cny_per_kwh, Some(0.4286));
        assert_eq!(result.unlinked_record_count, 1);
        assert_eq!(result.granularity, "day");
        assert_eq!(result.trend.len(), 2);
        assert_eq!(result.trend[0].period_start.to_string(), "2026-12-28");
        assert_eq!(result.trend[0].summary.paid_cny_per_kwh, Some(1.0));
        assert_eq!(result.trend[1].summary.paid_cny_per_kwh, Some(0.0));
    }

    #[test]
    fn settled_receipt_overrides_legacy_price_but_not_unpaid_or_discrepancies() {
        use crate::models::SwapReceipt;
        let at = Utc.with_ymd_and_hms(2026, 12, 1, 0, 0, 0).unwrap();
        let mut swap = swap_fixture("receipt", at, Some(10.0), 25.0, 25.0);
        let mut receipt = SwapReceipt {
            is_paid: Some(false),
            is_free_swap: Some(false),
            origin_price_cny: Some(25.0),
            actual_price_cny: Some(0.0),
            origin_electricity_fee_cny: Some(10.0),
            origin_service_fee_cny: Some(15.0),
            coupon_electricity_discount_cny: Some(10.0),
            coupon_service_discount_cny: Some(15.0),
            ..Default::default()
        };
        swap.receipt = Some(receipt.clone());
        assert_eq!(comparable_swap_price(&swap), None);
        receipt.is_paid = Some(true);
        swap.order_status_name = Some("换电已完成".into());
        swap.price_amount = Some(25.0); // list priceCash is not the settled amount
        swap.receipt = Some(receipt.clone());
        assert_eq!(comparable_swap_price(&swap), Some((10.0, 25.0, 0.0, 25.0)));
        // Contradictory fee breakdown, even by one cent, cannot enter the cohort.
        receipt.origin_service_fee_cny = Some(15.01);
        swap.receipt = Some(receipt.clone());
        assert_eq!(comparable_swap_price(&swap), None);
        receipt.origin_service_fee_cny = Some(15.0);
        receipt.coupon_service_discount_cny = None;
        swap.receipt = Some(receipt.clone());
        assert_eq!(comparable_swap_price(&swap), None);
        receipt.coupon_service_discount_cny = Some(15.0);
        receipt.actual_price_cny = None;
        swap.receipt = Some(receipt.clone());
        assert_eq!(comparable_swap_price(&swap), None);
        receipt.actual_price_cny = Some(0.0);
        swap.receipt = Some(receipt.clone());
        swap.order_status_name = Some("已退款".into());
        assert_eq!(comparable_swap_price(&swap), None);
        receipt.is_paid = None;
        swap.receipt = Some(receipt);
        swap.order_status_name = Some("已支付".into());
        swap.price_amount = Some(0.0);
        assert_eq!(comparable_swap_price(&swap), Some((10.0, 25.0, 0.0, 25.0)));
        swap.receipt = None;
        assert_eq!(comparable_swap_price(&swap), Some((10.0, 25.0, 0.0, 25.0)));
    }

    #[test]
    fn swap_price_missing_receipts_are_not_free_and_long_ranges_group() {
        let from = Utc.with_ymd_and_hms(2026, 10, 1, 0, 0, 0).unwrap();
        let mut missing = swap_fixture("missing", from, Some(10.0), 20.0, 0.0);
        missing.payment_items.clear();
        let r = swap_price_analysis(from, from + Duration::days(100), &[missing.clone()]);
        assert_eq!(r.granularity, "week");
        assert_eq!(r.summary.matched_order_count, 0);
        assert_eq!(r.summary.paid_cny_per_kwh, None);
        assert_eq!(r.trend[0].period_start.to_string(), "2026-09-28");
        assert_eq!(r.trend[0].summary.gross_cny_per_kwh, None);
        let r = swap_price_analysis(from, from + Duration::days(365), &[missing]);
        assert_eq!(r.granularity, "month");
        assert_eq!(r.trend[0].period_start.to_string(), "2026-10-01");
        let r = swap_price_analysis(from, from + Duration::days(1), &[]);
        assert!(r.trend.is_empty());
        assert_eq!(r.summary.paid_cny_per_kwh, None);
    }

    #[test]
    fn known_energy_share_remains_available_with_explicit_incomplete_coverage() {
        let from = Utc.with_ymd_and_hms(2026, 10, 1, 0, 0, 0).unwrap();
        let to = from + Duration::hours(1);
        let charging = ChargingEstimate {
            power_kwh: 10.0,
            power_segments: 1,
            uncovered_segments: 1,
            ..Default::default()
        };
        let result = calculate(from, to, &[], &charging, 0);
        assert_eq!(result.charging_energy_share_percent_of_known, Some(100.0));
        assert_eq!(result.swap_energy_share_percent_of_known, Some(0.0));
        assert!(!result.energy_coverage_complete);
    }

    #[test]
    fn charging_integral_clips_window_and_skips_long_gaps() {
        let from = Utc.with_ymd_and_hms(2026, 10, 1, 0, 5, 0).unwrap();
        let to = Utc.with_ymd_and_hms(2026, 10, 1, 0, 15, 0).unwrap();
        let samples = [
            sample(0, 60_000.0),
            sample(10, 60_000.0),
            sample(20, 60_000.0),
        ];
        assert!(
            (estimated_charging_kwh(&samples, &[], from, to)
                .known_kwh()
                .unwrap()
                - 10.0)
                .abs()
                < 1e-8
        );
        assert_eq!(
            estimated_charging_kwh(&[sample(0, 60_000.0), sample(20, 60_000.0)], &[], from, to)
                .known_kwh(),
            None
        );
        assert_eq!(
            estimated_charging_kwh(&[sample(0, 60_000.0), sample(20, 60_000.0)], &[], from, to)
                .uncovered_segments,
            1
        );
    }

    #[test]
    fn session_power_integral_uses_trapezoids_and_rejects_long_gaps() {
        let mut samples = vec![sample(10, 30_000.0), sample(0, 60_000.0)];
        assert_eq!(integrated_charging_power_kwh(&samples), Some(7.5));
        samples.push(sample(30, 30_000.0));
        assert_eq!(integrated_charging_power_kwh(&samples), Some(7.5));
    }

    #[test]
    fn missing_power_uses_last_swapped_battery_capacity_and_clips_soc_delta() {
        let from = Utc.with_ymd_and_hms(2026, 10, 1, 0, 5, 0).unwrap();
        let to = Utc.with_ymd_and_hms(2026, 10, 1, 0, 15, 0).unwrap();
        let samples = [
            VehicleChargingSample {
                charging_power: None,
                soc: Some(40.0),
                ..sample(0, 0.0)
            },
            VehicleChargingSample {
                charging_power: None,
                soc: Some(50.0),
                ..sample(10, 0.0)
            },
            VehicleChargingSample {
                charging_power: None,
                soc: Some(60.0),
                ..sample(20, 0.0)
            },
        ];
        let capacities = [SwapBatteryCapacity {
            occurred_at: from - Duration::hours(1),
            capacity_kwh: Some(75.0),
        }];
        let result = estimated_charging_kwh(&samples, &capacities, from, to);
        assert!((result.known_kwh().unwrap() - 7.5).abs() < 1e-8);
        assert_eq!(result.soc_segments, 2);
        assert_eq!(result.power_segments, 0);
        assert_eq!(result.uncovered_segments, 0);
    }

    #[test]
    fn power_wins_and_unknown_battery_does_not_invent_energy() {
        let from = Utc.with_ymd_and_hms(2026, 10, 1, 0, 0, 0).unwrap();
        let to = from + Duration::minutes(10);
        let samples = [sample(0, 60_000.0), sample(10, 60_000.0)];
        let result = estimated_charging_kwh(&samples, &[], from, to);
        assert_eq!(result.known_kwh(), Some(10.0));
        assert_eq!(result.power_segments, 1);

        let unknown = [
            VehicleChargingSample {
                charging_power: None,
                soc: Some(40.0),
                ..samples[0].clone()
            },
            VehicleChargingSample {
                charging_power: None,
                soc: Some(50.0),
                ..samples[1].clone()
            },
        ];
        let result = estimated_charging_kwh(&unknown, &[], from, to);
        assert_eq!(result.known_kwh(), None);
        assert_eq!(result.uncovered_segments, 1);
    }
}
