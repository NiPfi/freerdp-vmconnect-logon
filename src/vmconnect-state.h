// SPDX-License-Identifier: Apache-2.0
#ifndef VMCONNECT_STATE_H
#define VMCONNECT_STATE_H

/*
 * Pure per-session state helpers for the vmconnect-logon proxy module.
 * No WinPR/FreeRDP/pthread dependencies: callers serialize access.
 */
typedef struct
{
	int armed;
	int sent;
	int in_flight;
	unsigned long long arm_id;
	unsigned long failures;
} vmconnect_state;

static inline void vmconnect_state_arm(vmconnect_state* s, unsigned long long arm_id)
{
	if (!s)
		return;
	s->armed = 1;
	s->sent = 0;
	s->in_flight = 0;
	s->failures = 0;
	s->arm_id = arm_id;
}

static inline int vmconnect_state_take_attempt(vmconnect_state* s, unsigned long long* arm_id)
{
	if (!s || !s->armed || s->sent || s->in_flight)
		return 0;
	s->in_flight = 1;
	if (arm_id)
		*arm_id = s->arm_id;
	return 1;
}

/* Returns 1 if the completed attempt still belongs to the current arming. */
static inline int vmconnect_state_finish(vmconnect_state* s, unsigned long long arm_id, int ok)
{
	if (!s || s->arm_id != arm_id)
		return 0;
	s->in_flight = 0;
	if (ok)
	{
		s->sent = 1;
		s->failures = 0;
	}
	else
		s->failures++;
	return 1;
}

/* Log the first 3 failures of an arming, then every 100th failure. */
static inline int vmconnect_failure_should_log(unsigned long failures)
{
	if (failures == 0)
		return 0;
	if (failures <= 3)
		return 1;
	return (failures % 100) == 0;
}

#endif /* VMCONNECT_STATE_H */
