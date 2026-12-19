// SPDX-License-Identifier: GPL-2.0-only
/*
 * BBRv3 (Bottleneck Bandwidth and Round-trip propagation time v3)
 * KMI-Safe Standalone Implementation for Android 16 (Linux 6.12 GKI)
 *
 * Zero-ABI-impact guarantee:
 * - Zero modifications to struct tcp_sock, struct rate_sample,
 *   struct inet_connection_sock, or any exported KMI symbols/headers.
 * - Full per-socket state fits strictly inline inside icsk_ca_priv
 *   (sizeof(struct bbr3) == 104 <= ICSK_CA_PRIV_SIZE), enforced via BUILD_BUG_ON.
 */
#include <linux/module.h>
#include <net/tcp.h>
#include <linux/inet_diag.h>
#include <linux/inet.h>
#include <linux/random.h>
#include <linux/math64.h>

#define BW_SCALE 24
#define BW_UNIT (1 << BW_SCALE)

#define BBR3_SCALE 8
#define BBR3_UNIT (1 << BBR3_SCALE)

#define BBR3_INFINITE_U32 (~0U)

enum bbr3_mode {
	BBR3_STARTUP,
	BBR3_DRAIN,
	BBR3_PROBE_BW,
	BBR3_PROBE_RTT,
};

enum bbr3_cycle_phase {
	BBR3_BW_PROBE_UP = 0,
	BBR3_BW_PROBE_DOWN = 1,
	BBR3_BW_PROBE_CRUISE = 2,
	BBR3_BW_PROBE_REFILL = 3,
};

/* Compact per-socket BBRv3 state (<= ICSK_CA_PRIV_SIZE = 104 bytes on ARM64 GKI 6.12) */
struct bbr3 {
	u32	min_rtt_us;		/* min RTT in min_rtt_win_sec window */
	u32	min_rtt_stamp;		/* timestamp of min_rtt_us */
	u32	probe_rtt_done_stamp;	/* end time for PROBE_RTT */
	u32	probe_rtt_min_us;	/* min RTT in probe_rtt window */
	u32	probe_rtt_min_stamp;	/* timestamp of probe_rtt_min_us */
	u32	next_rtt_delivered;	/* scb->tx.delivered at end of round */
	u64	cycle_mstamp;		/* time of this cycle phase start */
	u32	mode:3,			/* current bbr3_mode */
		prev_ca_state:3,	/* CA state on previous ACK */
		inflight_hi_reduced:1,	/* throttled inflight_hi once this round */
		round_start:1,		/* start of packet-timed tx->ack round? */
		idle_restart:1,		/* restarting after idle? */
		probe_rtt_round_done:1,	/* a round-trip in PROBE_RTT? */
		cycle_idx:3,		/* current bbr3_cycle_phase */
		full_bw_reached:1,	/* reached full bw in Startup? */
		full_bw_cnt:2,		/* rounds without bw growth */
		loss_in_round:1,	/* packet loss observed this round */
		ecn_in_round:1,		/* ECN CE observed this round */
		extra_acked_win_rtts:5,	/* age of extra_acked, in round trips */
		extra_acked_win_idx:1,	/* current index in extra_acked[] */
		has_seen_rtt:1,		/* have we seen an RTT sample yet? */
		unused_flags:7;
	u32	pacing_gain:10,		/* current gain for pacing rate */
		cwnd_gain:10,		/* current gain for cwnd */
		unused_bits:12;
	u32	prior_cwnd;		/* cwnd saved before loss/probe_rtt */
	u32	bw_lo;			/* lower bound on sending bandwidth */
	u32	bw_hi[2];		/* max recent measured bw (2-cycle max) */
	u32	bw_latest;		/* max delivery rate in current round */
	u32	full_bw;		/* recent bw to estimate if pipe full */
	u32	inflight_lo;		/* lower bound on inflight */
	u32	inflight_hi;		/* upper bound on inflight */
	u32	inflight_latest;	/* max delivered in current round */
	u32	extra_acked[2];		/* max excess data ACKed in epoch */
	u32	extra_acked_delivered;	/* delivered at epoch start */
	u32	ack_epoch_mstamp;	/* start of ACK sampling epoch (us) */
	u32	bw_probe_up_acks;	/* packets ACKed since inflight_hi incr */
	u16	bw_probe_wait_ms;	/* ms to wait before next PROBE_UP */
	u16	bw_probe_up_cnt;	/* packets delivered per inflight_hi incr */
};

/* Runtime-tunable BBRv3 parameters (/sys/module/tcp_bbr3/parameters/) */
static unsigned int bbr3_min_rtt_win_sec = 10;
module_param(bbr3_min_rtt_win_sec, uint, 0644);
MODULE_PARM_DESC(bbr3_min_rtt_win_sec, "min_rtt filter window in seconds (default 10)");

static unsigned int bbr3_probe_rtt_mode_ms = 200;
module_param(bbr3_probe_rtt_mode_ms, uint, 0644);
MODULE_PARM_DESC(bbr3_probe_rtt_mode_ms, "duration of PROBE_RTT mode in ms (default 200)");

static unsigned int bbr3_probe_rtt_win_ms = 5000;
module_param(bbr3_probe_rtt_win_ms, uint, 0644);
MODULE_PARM_DESC(bbr3_probe_rtt_win_ms, "probe_rtt min window in ms (default 5000)");

static int bbr3_pacing_margin_percent = 1;
module_param(bbr3_pacing_margin_percent, int, 0644);
MODULE_PARM_DESC(bbr3_pacing_margin_percent, "pacing rate margin percent, 0-50 (default 1)");

static unsigned int bbr3_beta = BBR3_UNIT * 7 / 10;
module_param(bbr3_beta, uint, 0644);
MODULE_PARM_DESC(bbr3_beta, "loss multiplicative decrease factor in 1/256 units (default 179)");

static unsigned int bbr3_ecn_beta = BBR3_UNIT * 85 / 100;
module_param(bbr3_ecn_beta, uint, 0644);
MODULE_PARM_DESC(bbr3_ecn_beta, "ECN CE multiplicative decrease factor in 1/256 units (default 217)");

static unsigned int bbr3_loss_thresh = BBR3_UNIT * 2 / 100;
module_param(bbr3_loss_thresh, uint, 0644);
MODULE_PARM_DESC(bbr3_loss_thresh, "loss ratio threshold in 1/256 units (default 5)");

static unsigned int bbr3_ecn_thresh = BBR3_UNIT / 2;
module_param(bbr3_ecn_thresh, uint, 0644);
MODULE_PARM_DESC(bbr3_ecn_thresh, "ECN CE ratio threshold in 1/256 units (default 128)");

static unsigned int bbr3_inflight_headroom = BBR3_UNIT * 15 / 100;
module_param(bbr3_inflight_headroom, uint, 0644);
MODULE_PARM_DESC(bbr3_inflight_headroom, "inflight_hi headroom in 1/256 units (default 38)");

/* Fixed BBRv3 constants (per IETF draft-ietf-ccwg-bbr / Google BBRv3) */
static const u32 bbr3_cwnd_min_target = 4;
static const u32 bbr3_min_tso_rate = 1200000;

/* Startup gain = 2.77x (~710/256), Drain gain = 0.35x (~90/256) */
static const int bbr3_startup_pacing_gain = BBR3_UNIT * 277 / 100 + 1;
static const int bbr3_startup_cwnd_gain = BBR3_UNIT * 2;
static const int bbr3_drain_gain = BBR3_UNIT * 35 / 100;
static const int bbr3_cwnd_gain = BBR3_UNIT * 2;

/* PROBE_BW pacing gains: UP=1.25x, DOWN=0.90x, CRUISE=1.0x, REFILL=1.0x */
static const int bbr3_probe_bw_gain[] = {
	BBR3_UNIT * 5 / 4,	/* BBR3_BW_PROBE_UP */
	BBR3_UNIT * 9 / 10,	/* BBR3_BW_PROBE_DOWN */
	BBR3_UNIT,		/* BBR3_BW_PROBE_CRUISE */
	BBR3_UNIT,		/* BBR3_BW_PROBE_REFILL */
};

static const u32 bbr3_full_bw_thresh = BBR3_UNIT * 5 / 4;
static const u32 bbr3_full_bw_cnt = 3;
static const u32 bbr3_extra_acked_win_rtts = 5;
static const u32 bbr3_extra_acked_gain = BBR3_UNIT;
static const u32 bbr3_probe_rtt_cwnd_gain = BBR3_UNIT / 2;

static void bbr3_start_bw_probe_down(struct sock *sk);

static u32 bbr3_max_bw(const struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	return max(bbr->bw_hi[0], bbr->bw_hi[1]);
}

static u32 bbr3_bw(const struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	return min(bbr3_max_bw(sk), bbr->bw_lo);
}

static u32 bbr3_extra_acked(const struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	return max(bbr->extra_acked[0], bbr->extra_acked[1]);
}

static u64 bbr3_rate_bytes_per_sec(struct sock *sk, u64 rate, int gain)
{
	unsigned int mss = tcp_sk(sk)->mss_cache;
	int margin = clamp(READ_ONCE(bbr3_pacing_margin_percent), 0, 50);

	rate *= mss;
	rate = mul_u64_u32_shr(rate, (u32)gain, BBR3_SCALE);
	rate = mul_u64_u32_shr(rate, (u32)(USEC_PER_SEC / 100 * (100 - margin)),
			       BW_SCALE);
	rate = max(rate, 1ULL);
	return rate;
}

static unsigned long bbr3_bw_to_pacing_rate(struct sock *sk, u32 bw, int gain)
{
	u64 rate = bw;

	rate = bbr3_rate_bytes_per_sec(sk, rate, gain);
	rate = min_t(u64, rate, READ_ONCE(sk->sk_max_pacing_rate));
	return rate;
}

static void bbr3_init_pacing_rate_from_rtt(struct sock *sk)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);
	u64 bw;
	u32 rtt_us;

	if (tp->srtt_us) {
		rtt_us = max(tp->srtt_us >> 3, 1U);
		bbr->has_seen_rtt = 1;
	} else {
		rtt_us = USEC_PER_MSEC;
	}
	bw = (u64)tcp_snd_cwnd(tp) * BW_UNIT;
	do_div(bw, rtt_us);
	WRITE_ONCE(sk->sk_pacing_rate,
		   bbr3_bw_to_pacing_rate(sk, bw, bbr3_startup_pacing_gain));
}

static void bbr3_set_pacing_rate(struct sock *sk, u32 bw, int gain)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);
	unsigned long rate;

	if (unlikely(!bbr->has_seen_rtt && tp->srtt_us))
		bbr3_init_pacing_rate_from_rtt(sk);

	if (!bw)
		return;

	rate = bbr3_bw_to_pacing_rate(sk, bw, gain);
	if (bbr->full_bw_reached || rate > READ_ONCE(sk->sk_pacing_rate))
		WRITE_ONCE(sk->sk_pacing_rate, rate);
}

static u32 bbr3_min_tso_segs(struct sock *sk)
{
	return READ_ONCE(sk->sk_pacing_rate) < (bbr3_min_tso_rate >> 3) ? 1 : 2;
}

static u32 bbr3_tso_segs_goal(struct sock *sk)
{
	struct tcp_sock *tp = tcp_sk(sk);
	u32 mss = max_t(u32, tp->mss_cache, 1U);
	u32 segs, bytes;

	bytes = min_t(unsigned long,
		      READ_ONCE(sk->sk_pacing_rate) >> READ_ONCE(sk->sk_pacing_shift),
		      GSO_LEGACY_MAX_SIZE - 1 - MAX_TCP_HEADER);
	segs = max_t(u32, bytes / mss, bbr3_min_tso_segs(sk));

	return min(segs, 0x7FU);
}

static u32 bbr3_bdp(struct sock *sk, u32 bw, int gain)
{
	struct bbr3 *bbr = inet_csk_ca(sk);
	u64 w, bdp;

	if (unlikely(!bbr->min_rtt_us || bbr->min_rtt_us == BBR3_INFINITE_U32))
		return TCP_INIT_CWND;

	w = (u64)bw * bbr->min_rtt_us;
	w = mul_u64_u32_shr(w, (u32)gain, BBR3_SCALE);
	bdp = (w >> BW_SCALE) + !!(w & (BW_UNIT - 1));
	return (u32)min_t(u64, bdp, U32_MAX);
}

static u32 bbr3_quantization_budget(struct sock *sk, u32 cwnd)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	cwnd += 3 * bbr3_tso_segs_goal(sk);
	cwnd = (cwnd + 1) & ~1U;
	if (bbr->mode == BBR3_PROBE_BW && bbr->cycle_idx == BBR3_BW_PROBE_UP)
		cwnd += 2;
	return cwnd;
}

static u32 bbr3_inflight(struct sock *sk, u32 bw, int gain)
{
	u32 inflight;

	inflight = bbr3_bdp(sk, bw, gain);
	inflight = bbr3_quantization_budget(sk, inflight);
	return inflight;
}

static u32 bbr3_inflight_with_headroom(const struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);
	u32 headroom, headroom_fraction;

	if (bbr->inflight_hi == BBR3_INFINITE_U32)
		return BBR3_INFINITE_U32;

	headroom_fraction = min_t(u32, READ_ONCE(bbr3_inflight_headroom), BBR3_UNIT / 2);
	headroom = max_t(u32, 1, ((u64)bbr->inflight_hi * headroom_fraction) >> BBR3_SCALE);
	return max_t(u32, bbr->inflight_hi - headroom, bbr3_cwnd_min_target);
}

static u32 bbr3_probe_rtt_cwnd(struct sock *sk)
{
	return max_t(u32, bbr3_cwnd_min_target,
		     bbr3_bdp(sk, bbr3_bw(sk), bbr3_probe_rtt_cwnd_gain));
}

static void bbr3_reset_lower_bounds(struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	bbr->bw_lo = BBR3_INFINITE_U32;
	bbr->inflight_lo = BBR3_INFINITE_U32;
}

static void bbr3_bound_cwnd_for_inflight_model(struct sock *sk)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);
	u32 cap = BBR3_INFINITE_U32;

	if (bbr->mode == BBR3_PROBE_BW && bbr->cycle_idx != BBR3_BW_PROBE_CRUISE) {
		if (bbr->inflight_hi != BBR3_INFINITE_U32)
			cap = bbr->inflight_hi;
	} else {
		if (bbr->inflight_hi != BBR3_INFINITE_U32)
			cap = bbr3_inflight_with_headroom(sk);
	}

	cap = min(cap, bbr->inflight_lo);
	cap = max(cap, bbr3_cwnd_min_target);
	tcp_snd_cwnd_set(tp, min(tcp_snd_cwnd(tp), cap));
}

static void bbr3_save_cwnd(struct sock *sk)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);

	if (bbr->prev_ca_state < TCP_CA_Recovery && bbr->mode != BBR3_PROBE_RTT)
		bbr->prior_cwnd = tcp_snd_cwnd(tp);
	else
		bbr->prior_cwnd = max(bbr->prior_cwnd, tcp_snd_cwnd(tp));
}

static void bbr3_update_round_start(struct sock *sk, const struct rate_sample *rs)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);

	bbr->round_start = 0;
	if (rs->delivered > 0 && !before(rs->prior_delivered, bbr->next_rtt_delivered)) {
		bbr->next_rtt_delivered = tp->delivered;
		bbr->round_start = 1;
	}
}

static void bbr3_advance_max_bw_filter(struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	if (!bbr->bw_hi[1]) {
		if (bbr->bw_latest)
			bbr->bw_hi[0] = bbr->bw_latest;
		return;
	}
	bbr->bw_hi[0] = bbr->bw_hi[1];
	bbr->bw_hi[1] = 0;
}

static void bbr3_update_bw(struct sock *sk, const struct rate_sample *rs)
{
	struct bbr3 *bbr = inet_csk_ca(sk);
	u64 bw;

	if (rs->delivered < 0 || rs->interval_us <= 0)
		return;

	bw = div64_u64((u64)rs->delivered * BW_UNIT, (u64)rs->interval_us);
	bw = min_t(u64, bw, BBR3_INFINITE_U32 - 1);
	if (!rs->is_app_limited || bw >= bbr3_max_bw(sk)) {
		if ((u32)bw > bbr->bw_hi[1])
			bbr->bw_hi[1] = (u32)bw;
	}
	if ((u32)bw > bbr->bw_latest)
		bbr->bw_latest = (u32)bw;
	if ((u32)rs->delivered > bbr->inflight_latest)
		bbr->inflight_latest = (u32)rs->delivered;
}

static void bbr3_update_ack_aggregation(struct sock *sk,
					const struct rate_sample *rs)
{
	u32 epoch_us, extra_acked;
	u64 expected_acked;
	struct bbr3 *bbr = inet_csk_ca(sk);
	struct tcp_sock *tp = tcp_sk(sk);
	u32 now_us = (u32)tp->tcp_mstamp;

	if (!bbr3_extra_acked_gain || rs->acked_sacked <= 0 ||
	    rs->delivered < 0 || rs->interval_us <= 0)
		return;

	if (bbr->round_start) {
		bbr->extra_acked_win_rtts = min_t(u32, 0x1F,
						  bbr->extra_acked_win_rtts + 1);
		if (bbr->extra_acked_win_rtts >= bbr3_extra_acked_win_rtts) {
			bbr->extra_acked_win_rtts = 0;
			bbr->extra_acked_win_idx = bbr->extra_acked_win_idx ? 0 : 1;
			bbr->extra_acked[bbr->extra_acked_win_idx] = 0;
		}
	}

	epoch_us = now_us - bbr->ack_epoch_mstamp;
	expected_acked = ((u64)bbr3_bw(sk) * epoch_us) >> BW_SCALE;
	if ((u64)bbr->extra_acked_delivered <= expected_acked ||
	    bbr->extra_acked_delivered + rs->acked_sacked >= (1U << 20)) {
		bbr->extra_acked_delivered = 0;
		bbr->ack_epoch_mstamp = now_us;
		expected_acked = 0;
	}

	bbr->extra_acked_delivered += rs->acked_sacked;
	extra_acked = bbr->extra_acked_delivered - (u32)expected_acked;
	extra_acked = min(extra_acked, tcp_snd_cwnd(tp));
	if (extra_acked > bbr->extra_acked[bbr->extra_acked_win_idx])
		bbr->extra_acked[bbr->extra_acked_win_idx] = extra_acked;
}

static bool bbr3_is_inflight_too_high(const struct sock *sk,
				      const struct rate_sample *rs,
				      bool *out_loss)
{
	u32 loss_thresh, ecn_thresh, prior_in_flight;
	u32 loss_param = clamp_t(u32, READ_ONCE(bbr3_loss_thresh), 1U, BBR3_UNIT);
	u32 ecn_param = clamp_t(u32, READ_ONCE(bbr3_ecn_thresh), 1U, BBR3_UNIT);

	if (out_loss)
		*out_loss = false;

	if (rs->losses > 0 && rs->prior_in_flight > 0) {
		prior_in_flight = rs->prior_in_flight;
		loss_thresh = ((u64)prior_in_flight * loss_param) >> BBR3_SCALE;
		if ((u32)rs->losses > max_t(u32, loss_thresh, 1U)) {
			if (out_loss)
				*out_loss = true;
			return true;
		}
	}
	if (rs->delivered_ce > 0 && rs->delivered > 0) {
		ecn_thresh = ((u64)(u32)rs->delivered * ecn_param) >> BBR3_SCALE;
		if ((u32)rs->delivered_ce > max_t(u32, ecn_thresh, 1U))
			return true;
	}
	return false;
}

static void bbr3_handle_inflight_too_high(struct sock *sk,
					  const struct rate_sample *rs,
					  bool is_loss)
{
	struct bbr3 *bbr = inet_csk_ca(sk);
	u32 beta_inflight, delivered;
	u32 beta = is_loss ?
		clamp_t(u32, READ_ONCE(bbr3_beta), BBR3_UNIT / 4, BBR3_UNIT) :
		clamp_t(u32, READ_ONCE(bbr3_ecn_beta), BBR3_UNIT / 4, BBR3_UNIT);

	if (bbr->inflight_hi_reduced)
		return;
	bbr->inflight_hi_reduced = 1;

	if (rs->prior_in_flight > 0) {
		beta_inflight = ((u64)rs->prior_in_flight * beta) >> BBR3_SCALE;
		delivered = rs->delivered > 0 ? (u32)rs->delivered : 0U;
		bbr->inflight_hi = max(delivered, beta_inflight);
	}
	if (bbr->mode == BBR3_PROBE_BW && bbr->cycle_idx == BBR3_BW_PROBE_UP) {
		bbr->cycle_idx = BBR3_BW_PROBE_DOWN;
		bbr->cycle_mstamp = tcp_sk(sk)->tcp_mstamp;
		bbr->bw_probe_wait_ms = 2000 + get_random_u32_below(1000);
	}
}

static void bbr3_adapt_lower_bounds(struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);
	u32 bw_lo_target, inflight_lo_target, beta;

	if (bbr->mode == BBR3_PROBE_BW && bbr->cycle_idx == BBR3_BW_PROBE_UP)
		return;

	if (bbr->loss_in_round || bbr->ecn_in_round) {
		if (bbr->bw_lo == BBR3_INFINITE_U32)
			bbr->bw_lo = bbr3_max_bw(sk);
		if (bbr->inflight_lo == BBR3_INFINITE_U32)
			bbr->inflight_lo = tcp_snd_cwnd(tcp_sk(sk));

		beta = bbr->loss_in_round ?
			clamp_t(u32, READ_ONCE(bbr3_beta), BBR3_UNIT / 4, BBR3_UNIT) :
			clamp_t(u32, READ_ONCE(bbr3_ecn_beta), BBR3_UNIT / 4, BBR3_UNIT);
		bw_lo_target = ((u64)bbr->bw_lo * beta) >> BBR3_SCALE;
		bbr->bw_lo = max(bbr->bw_latest, bw_lo_target);

		inflight_lo_target = ((u64)bbr->inflight_lo * beta) >> BBR3_SCALE;
		bbr->inflight_lo = max(bbr->inflight_latest, inflight_lo_target);
		bbr->inflight_lo = max(bbr->inflight_lo, bbr3_cwnd_min_target);
	}
}

static void bbr3_check_full_bw_reached(struct sock *sk,
				       const struct rate_sample *rs)
{
	struct bbr3 *bbr = inet_csk_ca(sk);
	u32 bw_thresh;

	if (bbr->full_bw_reached || !bbr->round_start || rs->is_app_limited)
		return;

	bw_thresh = ((u64)bbr->full_bw * bbr3_full_bw_thresh) >> BBR3_SCALE;
	if (bbr3_max_bw(sk) >= bw_thresh) {
		bbr->full_bw = bbr3_max_bw(sk);
		bbr->full_bw_cnt = 0;
		return;
	}
	++bbr->full_bw_cnt;
	bbr->full_bw_reached = bbr->full_bw_cnt >= bbr3_full_bw_cnt;
}

static void bbr3_start_bw_probe_down(struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	bbr->mode = BBR3_PROBE_BW;
	bbr->cycle_idx = BBR3_BW_PROBE_DOWN;
	bbr->cycle_mstamp = tcp_sk(sk)->tcp_mstamp;
	bbr->bw_probe_wait_ms = 2000 + get_random_u32_below(1000);
	bbr3_reset_lower_bounds(sk);
}

static void bbr3_start_bw_probe_cruise(struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	if (bbr->inflight_lo != BBR3_INFINITE_U32)
		bbr->inflight_lo = min(bbr->inflight_lo, bbr->inflight_hi);
	bbr->cycle_idx = BBR3_BW_PROBE_CRUISE;
}

static void bbr3_start_bw_probe_refill(struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	bbr3_reset_lower_bounds(sk);
	bbr->bw_probe_up_acks = 0;
	bbr->cycle_idx = BBR3_BW_PROBE_REFILL;
	bbr->next_rtt_delivered = tcp_sk(sk)->delivered;
}

static void bbr3_start_bw_probe_up(struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	bbr->next_rtt_delivered = tcp_sk(sk)->delivered;
	bbr->cycle_mstamp = tcp_sk(sk)->tcp_mstamp;
	bbr->cycle_idx = BBR3_BW_PROBE_UP;
	bbr->bw_probe_up_cnt = clamp_t(u32, tcp_snd_cwnd(tcp_sk(sk)), 1U, U16_MAX);
	bbr->bw_probe_up_acks = 0;
}

static void bbr3_update_cycle_phase(struct sock *sk,
				    const struct rate_sample *rs)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);
	u32 inflight = tcp_packets_in_flight(tp);
	u64 elapsed_us = tcp_stamp_us_delta(tp->tcp_mstamp, bbr->cycle_mstamp);
	u32 min_rtt_us = (bbr->min_rtt_us && bbr->min_rtt_us != BBR3_INFINITE_U32) ?
			 bbr->min_rtt_us : USEC_PER_MSEC;
	u32 bdp = bbr3_bdp(sk, bbr3_bw(sk), BBR3_UNIT);

	if (bbr->mode != BBR3_PROBE_BW)
		return;

	switch (bbr->cycle_idx) {
	case BBR3_BW_PROBE_DOWN:
		if (bbr->round_start)
			bbr3_advance_max_bw_filter(sk);
		if (inflight <= bdp || elapsed_us >= (u64)min_rtt_us)
			bbr3_start_bw_probe_cruise(sk);
		break;

	case BBR3_BW_PROBE_CRUISE:
		if (!rs->is_app_limited &&
		    elapsed_us >= (u64)bbr->bw_probe_wait_ms * USEC_PER_MSEC)
			bbr3_start_bw_probe_refill(sk);
		break;

	case BBR3_BW_PROBE_REFILL:
		if (bbr->round_start)
			bbr3_start_bw_probe_up(sk);
		break;

	case BBR3_BW_PROBE_UP:
		if (bbr->inflight_hi != BBR3_INFINITE_U32 && rs->acked_sacked > 0) {
			bbr->bw_probe_up_acks += rs->acked_sacked;
			if (bbr->bw_probe_up_acks >= bbr->bw_probe_up_cnt) {
				u32 delta = bbr->bw_probe_up_acks / bbr->bw_probe_up_cnt;

				bbr->bw_probe_up_acks -= delta * bbr->bw_probe_up_cnt;
				bbr->inflight_hi += delta;
			}
		}
		if (inflight >= bbr3_inflight(sk, bbr3_max_bw(sk),
					      bbr3_probe_bw_gain[BBR3_BW_PROBE_UP]) &&
		    elapsed_us >= (u64)min_rtt_us) {
			bbr3_start_bw_probe_down(sk);
		}
		break;

	default:
		break;
	}
}

static void bbr3_check_drain(struct sock *sk, const struct rate_sample *rs)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	if (bbr->mode == BBR3_STARTUP &&
	    (bbr->full_bw_reached || bbr3_is_inflight_too_high(sk, rs, NULL))) {
		bbr->mode = BBR3_DRAIN;
		bbr->full_bw_reached = 1;
		tcp_sk(sk)->snd_ssthresh = bbr3_inflight(sk, bbr3_max_bw(sk), BBR3_UNIT);
	}
	if (bbr->mode == BBR3_DRAIN &&
	    tcp_packets_in_flight(tcp_sk(sk)) <=
	    bbr3_inflight(sk, bbr3_max_bw(sk), BBR3_UNIT)) {
		bbr3_start_bw_probe_down(sk);
	}
}

static void bbr3_check_probe_rtt_done(struct sock *sk)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);

	if (!(bbr->probe_rtt_done_stamp &&
	      after(tcp_jiffies32, bbr->probe_rtt_done_stamp)))
		return;

	if (bbr->probe_rtt_min_us > 0 && bbr->probe_rtt_min_us != BBR3_INFINITE_U32)
		bbr->min_rtt_us = bbr->probe_rtt_min_us;
	bbr->min_rtt_stamp = tcp_jiffies32;
	tcp_snd_cwnd_set(tp, max(tcp_snd_cwnd(tp), bbr->prior_cwnd));
	if (!bbr->full_bw_reached)
		bbr->mode = BBR3_STARTUP;
	else
		bbr3_start_bw_probe_down(sk);
}

static void bbr3_update_min_rtt(struct sock *sk, const struct rate_sample *rs)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);
	u32 min_rtt_win = clamp_t(u32, READ_ONCE(bbr3_min_rtt_win_sec), 1U, 300U);
	u32 probe_rtt_win = clamp_t(u32, READ_ONCE(bbr3_probe_rtt_win_ms), 500U, 60000U);
	u32 probe_rtt_ms = min_t(u32, READ_ONCE(bbr3_probe_rtt_mode_ms), 5000U);
	bool filter_expired;

	filter_expired = after(tcp_jiffies32,
			       bbr->min_rtt_stamp + min_rtt_win * HZ);
	if (rs->rtt_us > 0) {
		if (!bbr->min_rtt_us || (u32)rs->rtt_us < bbr->min_rtt_us ||
		    (filter_expired && !rs->is_ack_delayed)) {
			bbr->min_rtt_us = (u32)rs->rtt_us;
			bbr->min_rtt_stamp = tcp_jiffies32;
		}

		if (!bbr->probe_rtt_min_us || (u32)rs->rtt_us < bbr->probe_rtt_min_us ||
		    after(tcp_jiffies32,
			  bbr->probe_rtt_min_stamp + msecs_to_jiffies(probe_rtt_win))) {
			bbr->probe_rtt_min_us = (u32)rs->rtt_us;
			bbr->probe_rtt_min_stamp = tcp_jiffies32;
		}
	}

	if (probe_rtt_ms > 0 && filter_expired &&
	    !bbr->idle_restart && bbr->mode != BBR3_PROBE_RTT) {
		bbr->mode = BBR3_PROBE_RTT;
		bbr3_save_cwnd(sk);
		bbr->probe_rtt_done_stamp = 0;
		bbr->next_rtt_delivered = tp->delivered;
	}

	if (bbr->mode == BBR3_PROBE_RTT) {
		tp->app_limited =
			(tp->delivered + tcp_packets_in_flight(tp)) ? : 1;
		if (!bbr->probe_rtt_done_stamp &&
		    tcp_packets_in_flight(tp) <= bbr3_probe_rtt_cwnd(sk)) {
			bbr->probe_rtt_done_stamp = tcp_jiffies32 +
				msecs_to_jiffies(probe_rtt_ms);
			bbr->probe_rtt_round_done = 0;
			bbr->next_rtt_delivered = tp->delivered;
		} else if (bbr->probe_rtt_done_stamp) {
			if (bbr->round_start)
				bbr->probe_rtt_round_done = 1;
			if (bbr->probe_rtt_round_done)
				bbr3_check_probe_rtt_done(sk);
		}
	}
	if (rs->delivered > 0)
		bbr->idle_restart = 0;
}

static void bbr3_update_gains(struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	switch (bbr->mode) {
	case BBR3_STARTUP:
		bbr->pacing_gain = bbr3_startup_pacing_gain;
		bbr->cwnd_gain = bbr3_startup_cwnd_gain;
		break;
	case BBR3_DRAIN:
		bbr->pacing_gain = bbr3_drain_gain;
		bbr->cwnd_gain = bbr3_startup_cwnd_gain;
		break;
	case BBR3_PROBE_BW:
		bbr->pacing_gain = bbr3_probe_bw_gain[bbr->cycle_idx];
		bbr->cwnd_gain = bbr3_cwnd_gain;
		break;
	case BBR3_PROBE_RTT:
		bbr->pacing_gain = BBR3_UNIT;
		bbr->cwnd_gain = BBR3_UNIT;
		break;
	default:
		break;
	}
}

static void bbr3_set_cwnd(struct sock *sk, u32 acked, u32 bw, int gain)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);
	u32 cwnd = tcp_snd_cwnd(tp), target_cwnd;

	if (bbr->prev_ca_state >= TCP_CA_Recovery &&
	    inet_csk(sk)->icsk_ca_state < TCP_CA_Recovery) {
		cwnd = max(cwnd, bbr->prior_cwnd);
	}

	target_cwnd = bbr3_bdp(sk, bw, gain);
	target_cwnd += bbr3_extra_acked(sk);
	target_cwnd = bbr3_quantization_budget(sk, target_cwnd);

	if (bbr->full_bw_reached)
		cwnd = min(cwnd + acked, target_cwnd);
	else if (cwnd < target_cwnd || tp->delivered < TCP_INIT_CWND)
		cwnd = cwnd + acked;
	cwnd = max(cwnd, bbr3_cwnd_min_target);

	tcp_snd_cwnd_set(tp, min(cwnd, tp->snd_cwnd_clamp));
	if (bbr->mode == BBR3_PROBE_RTT)
		tcp_snd_cwnd_set(tp, min(tcp_snd_cwnd(tp), bbr3_probe_rtt_cwnd(sk)));
	else
		bbr3_bound_cwnd_for_inflight_model(sk);
}

static void bbr3_main(struct sock *sk, u32 ack, int flag,
		      const struct rate_sample *rs)
{
	struct bbr3 *bbr = inet_csk_ca(sk);
	bool too_high_loss = false;
	u32 bw;

	bbr3_update_round_start(sk, rs);
	if (bbr->round_start) {
		bbr3_adapt_lower_bounds(sk);
		bbr->loss_in_round = 0;
		bbr->ecn_in_round = 0;
		bbr->inflight_hi_reduced = 0;
		bbr->bw_latest = 0;
		bbr->inflight_latest = 0;
	}

	bbr3_update_bw(sk, rs);
	bbr3_update_ack_aggregation(sk, rs);

	if (rs->losses > 0)
		bbr->loss_in_round = 1;
	if (rs->delivered_ce > 0)
		bbr->ecn_in_round = 1;
	if ((rs->losses > 0 || rs->delivered_ce > 0) &&
	    bbr3_is_inflight_too_high(sk, rs, &too_high_loss))
		bbr3_handle_inflight_too_high(sk, rs, too_high_loss);

	bbr3_update_cycle_phase(sk, rs);
	bbr3_check_full_bw_reached(sk, rs);
	bbr3_check_drain(sk, rs);
	bbr3_update_min_rtt(sk, rs);
	bbr3_update_gains(sk);

	bw = bbr3_bw(sk);
	bbr3_set_pacing_rate(sk, bw, bbr->pacing_gain);
	if (rs->acked_sacked > 0) {
		bbr3_set_cwnd(sk, rs->acked_sacked, bw, bbr->cwnd_gain);
	} else {
		struct tcp_sock *tp = tcp_sk(sk);

		if (bbr->mode == BBR3_PROBE_RTT)
			tcp_snd_cwnd_set(tp, min(tcp_snd_cwnd(tp),
						 bbr3_probe_rtt_cwnd(sk)));
		else
			bbr3_bound_cwnd_for_inflight_model(sk);
	}
	bbr->prev_ca_state = inet_csk(sk)->icsk_ca_state;
}

static void bbr3_init(struct sock *sk)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);

	BUILD_BUG_ON(sizeof(struct bbr3) > ICSK_CA_PRIV_SIZE);

	tp->snd_ssthresh = TCP_INFINITE_SSTHRESH;
	bbr->min_rtt_us = tcp_min_rtt(tp);
	if (!bbr->min_rtt_us)
		bbr->min_rtt_us = BBR3_INFINITE_U32;
	bbr->min_rtt_stamp = tcp_jiffies32;
	bbr->probe_rtt_min_us = bbr->min_rtt_us;
	bbr->probe_rtt_min_stamp = tcp_jiffies32;
	bbr->probe_rtt_done_stamp = 0;
	bbr->prior_cwnd = 0;
	bbr->mode = BBR3_STARTUP;
	bbr->cycle_idx = BBR3_BW_PROBE_UP;
	bbr->pacing_gain = bbr3_startup_pacing_gain;
	bbr->cwnd_gain = bbr3_startup_cwnd_gain;
	bbr->has_seen_rtt = 0;
	bbr->unused_flags = 0;
	bbr->unused_bits = 0;
	bbr->bw_lo = BBR3_INFINITE_U32;
	bbr->bw_hi[0] = 0;
	bbr->bw_hi[1] = 0;
	bbr->bw_latest = 0;
	bbr->full_bw = 0;
	bbr->full_bw_reached = 0;
	bbr->full_bw_cnt = 0;
	bbr->inflight_lo = BBR3_INFINITE_U32;
	bbr->inflight_hi = BBR3_INFINITE_U32;
	bbr->inflight_latest = 0;
	bbr->extra_acked[0] = 0;
	bbr->extra_acked[1] = 0;
	bbr->extra_acked_delivered = 0;
	bbr->ack_epoch_mstamp = (u32)tp->tcp_mstamp;
	bbr->extra_acked_win_rtts = 0;
	bbr->extra_acked_win_idx = 0;
	bbr->bw_probe_wait_ms = 2000;
	bbr->bw_probe_up_cnt = 1;
	bbr->bw_probe_up_acks = 0;
	bbr->next_rtt_delivered = tp->delivered;
	bbr->cycle_mstamp = tp->tcp_mstamp;
	bbr->prev_ca_state = TCP_CA_Open;
	bbr->inflight_hi_reduced = 0;
	bbr->round_start = 0;
	bbr->idle_restart = 0;
	bbr->probe_rtt_round_done = 0;
	bbr->loss_in_round = 0;
	bbr->ecn_in_round = 0;

	cmpxchg(&sk->sk_pacing_status, SK_PACING_NONE, SK_PACING_NEEDED);
	bbr3_init_pacing_rate_from_rtt(sk);
}

static u32 bbr3_sndbuf_expand(struct sock *sk)
{
	return 3;
}

static u32 bbr3_undo_cwnd(struct sock *sk)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	bbr->full_bw = 0;
	bbr->full_bw_cnt = 0;
	bbr->loss_in_round = 0;
	bbr->ecn_in_round = 0;
	bbr->inflight_hi_reduced = 0;
	bbr3_reset_lower_bounds(sk);
	return tcp_snd_cwnd(tcp_sk(sk));
}

static u32 bbr3_ssthresh(struct sock *sk)
{
	bbr3_save_cwnd(sk);
	return tcp_sk(sk)->snd_ssthresh;
}

static void bbr3_set_state(struct sock *sk, u8 new_state)
{
	struct bbr3 *bbr = inet_csk_ca(sk);

	if (new_state == TCP_CA_Loss) {
		bbr->prev_ca_state = TCP_CA_Loss;
		bbr->full_bw = 0;
		bbr->round_start = 1;
		bbr->loss_in_round = 1;
	}
}

static void bbr3_cwnd_event(struct sock *sk, enum tcp_ca_event event)
{
	struct tcp_sock *tp = tcp_sk(sk);
	struct bbr3 *bbr = inet_csk_ca(sk);

	if (event == CA_EVENT_TX_START && tp->app_limited) {
		bbr->idle_restart = 1;
		bbr->ack_epoch_mstamp = (u32)tp->tcp_mstamp;
		bbr->extra_acked_delivered = 0;
		if (bbr->mode == BBR3_PROBE_BW)
			bbr3_set_pacing_rate(sk, bbr3_bw(sk), BBR3_UNIT);
		else if (bbr->mode == BBR3_PROBE_RTT)
			bbr3_check_probe_rtt_done(sk);
	}
}

static size_t bbr3_get_info(struct sock *sk, u32 ext, int *attr,
			    union tcp_cc_info *info)
{
	if (ext & (1 << (INET_DIAG_BBRINFO - 1)) ||
	    ext & (1 << (INET_DIAG_VEGASINFO - 1))) {
		struct bbr3 *bbr = inet_csk_ca(sk);
		u64 bw = bbr3_bw(sk);

		bw = bw * tcp_sk(sk)->mss_cache * USEC_PER_SEC >> BW_SCALE;
		memset(&info->bbr, 0, sizeof(info->bbr));
		info->bbr.bbr_bw_lo		= (u32)bw;
		info->bbr.bbr_bw_hi		= (u32)(bw >> 32);
		info->bbr.bbr_min_rtt		= bbr->min_rtt_us;
		info->bbr.bbr_pacing_gain	= bbr->pacing_gain;
		info->bbr.bbr_cwnd_gain		= bbr->cwnd_gain;
		*attr = INET_DIAG_BBRINFO;
		return sizeof(info->bbr);
	}
	return 0;
}

static struct tcp_congestion_ops tcp_bbr3_cong_ops __read_mostly = {
	.flags		= TCP_CONG_NON_RESTRICTED,
	.name		= "bbr3",
	.owner		= THIS_MODULE,
	.init		= bbr3_init,
	.cong_control	= bbr3_main,
	.sndbuf_expand	= bbr3_sndbuf_expand,
	.undo_cwnd	= bbr3_undo_cwnd,
	.cwnd_event	= bbr3_cwnd_event,
	.ssthresh	= bbr3_ssthresh,
	.min_tso_segs	= bbr3_min_tso_segs,
	.get_info	= bbr3_get_info,
	.set_state	= bbr3_set_state,
};

static int __init bbr3_register(void)
{
	BUILD_BUG_ON(sizeof(struct bbr3) > ICSK_CA_PRIV_SIZE);
	return tcp_register_congestion_control(&tcp_bbr3_cong_ops);
}

static void __exit bbr3_unregister(void)
{
	tcp_unregister_congestion_control(&tcp_bbr3_cong_ops);
}

module_init(bbr3_register);
module_exit(bbr3_unregister);

MODULE_AUTHOR("wen2297 <wen2297@users.noreply.github.com>");
MODULE_LICENSE("Dual BSD/GPL");
MODULE_DESCRIPTION("KMI-Safe TCP BBRv3 (Bottleneck Bandwidth and RTT v3) for android16-6.12");
