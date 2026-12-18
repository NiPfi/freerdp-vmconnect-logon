// SPDX-License-Identifier: Apache-2.0
#include <stdio.h>

#include "vmconnect-state.h"
#include "vmconnect-version.h"

static int failures = 0;

#define CHECK(cond)                                                              \
	do                                                                           \
	{                                                                            \
		if (!(cond))                                                             \
		{                                                                        \
			fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);     \
			failures++;                                                          \
		}                                                                        \
	} while (0)

static void test_state(void)
{
	vmconnect_state s = { 0 };
	unsigned long long id = 0;

	/* Not armed: no attempt. */
	CHECK(!vmconnect_state_take_attempt(&s, &id));

	/* Arm and take exactly one in-flight attempt. */
	vmconnect_state_arm(&s, 10);
	CHECK(s.armed && !s.sent && !s.in_flight && s.failures == 0);
	CHECK(vmconnect_state_take_attempt(&s, &id));
	CHECK(id == 10);
	CHECK(s.in_flight);
	CHECK(!vmconnect_state_take_attempt(&s, &id));

	/* Stale generation completion is ignored. */
	CHECK(!vmconnect_state_finish(&s, 9, 1));
	CHECK(s.in_flight && !s.sent);

	/* Failed attempt resets in-flight so next input retries. */
	CHECK(vmconnect_state_finish(&s, 10, 0));
	CHECK(!s.in_flight && !s.sent && s.failures == 1);
	CHECK(vmconnect_state_take_attempt(&s, &id));
	CHECK(id == 10);
	CHECK(vmconnect_state_finish(&s, 10, 0));
	CHECK(s.failures == 2 && !s.sent);

	/* Successful retry marks sent and disarms further attempts. */
	CHECK(vmconnect_state_take_attempt(&s, &id));
	CHECK(vmconnect_state_finish(&s, 10, 1));
	CHECK(s.sent && !s.in_flight && s.failures == 0);
	CHECK(!vmconnect_state_take_attempt(&s, &id));

	/* Re-arm starts a fresh arming with a new id. */
	vmconnect_state_arm(&s, 11);
	CHECK(s.armed && !s.sent && !s.in_flight && s.failures == 0);
	CHECK(vmconnect_state_take_attempt(&s, &id));
	CHECK(id == 11);
	CHECK(vmconnect_state_finish(&s, 11, 0));
	CHECK(s.failures == 1);

	/* Rate limit: first 3 failures, then every 100th. */
	CHECK(!vmconnect_failure_should_log(0));
	CHECK(vmconnect_failure_should_log(1));
	CHECK(vmconnect_failure_should_log(2));
	CHECK(vmconnect_failure_should_log(3));
	for (unsigned long i = 4; i < 100; i++)
		CHECK(!vmconnect_failure_should_log(i));
	CHECK(vmconnect_failure_should_log(100));
	CHECK(!vmconnect_failure_should_log(101));
	CHECK(!vmconnect_failure_should_log(199));
	CHECK(vmconnect_failure_should_log(200));
}

static void test_version(void)
{
	vmconnect_version v = { 0, 0, 0 };

	/* Strict parser accepts X.Y.Z and extracts components. */
	CHECK(vmconnect_version_parse("3.33.1", &v));
	CHECK(v.major == 3 && v.minor == 33 && v.patch == 1);
	CHECK(vmconnect_version_parse("0.0.0", &v));
	CHECK(v.major == 0 && v.minor == 0 && v.patch == 0);
	CHECK(vmconnect_version_parse("12.345.6789", &v));
	CHECK(v.major == 12 && v.minor == 345 && v.patch == 6789);

	/* Rejects missing, empty, truncated, extended and non-numeric input. */
	CHECK(!vmconnect_version_parse(NULL, &v));
	CHECK(!vmconnect_version_parse("", &v));
	CHECK(!vmconnect_version_parse("3", &v));
	CHECK(!vmconnect_version_parse("3.33", &v));
	CHECK(!vmconnect_version_parse("3.33.", &v));
	CHECK(!vmconnect_version_parse(".3.33", &v));
	CHECK(!vmconnect_version_parse("3..33", &v));
	CHECK(!vmconnect_version_parse("3.33.1.2", &v));
	CHECK(!vmconnect_version_parse("3.33.x", &v));
	CHECK(!vmconnect_version_parse("3.33.1-rc1", &v));
	CHECK(!vmconnect_version_parse(" 3.33.1", &v));
	CHECK(!vmconnect_version_parse("3.33.1 ", &v));
	CHECK(!vmconnect_version_parse("-3.33.1", &v));
	CHECK(!vmconnect_version_parse("3.33.9999999999", &v));

	/* Same major/minor allowed regardless of patch. */
	CHECK(vmconnect_version_check("3.33.0", 3, 33) == VMCONNECT_VERSION_COMPATIBLE);
	CHECK(vmconnect_version_check("3.33.1", 3, 33) == VMCONNECT_VERSION_COMPATIBLE);
	CHECK(vmconnect_version_check("3.33.2", 3, 33) == VMCONNECT_VERSION_COMPATIBLE);
	CHECK(vmconnect_version_check("3.33.99", 3, 33) == VMCONNECT_VERSION_COMPATIBLE);

	/* Different major or minor rejected. */
	CHECK(vmconnect_version_check("3.34.0", 3, 33) == VMCONNECT_VERSION_INCOMPATIBLE);
	CHECK(vmconnect_version_check("3.32.9", 3, 33) == VMCONNECT_VERSION_INCOMPATIBLE);
	CHECK(vmconnect_version_check("4.0.0", 3, 33) == VMCONNECT_VERSION_INCOMPATIBLE);
	CHECK(vmconnect_version_check("2.33.1", 3, 33) == VMCONNECT_VERSION_INCOMPATIBLE);
	CHECK(vmconnect_version_check("3.33.1", 3, 34) == VMCONNECT_VERSION_INCOMPATIBLE);

	/* Missing and empty reported unavailable. */
	CHECK(vmconnect_version_check(NULL, 3, 33) == VMCONNECT_VERSION_UNAVAILABLE);
	CHECK(vmconnect_version_check("", 3, 33) == VMCONNECT_VERSION_UNAVAILABLE);

	/* Malformed strings rejected. */
	CHECK(vmconnect_version_check("3.33", 3, 33) == VMCONNECT_VERSION_MALFORMED);
	CHECK(vmconnect_version_check("3.33.x", 3, 33) == VMCONNECT_VERSION_MALFORMED);
	CHECK(vmconnect_version_check("3.33.1.2", 3, 33) == VMCONNECT_VERSION_MALFORMED);
	CHECK(vmconnect_version_check("garbage", 3, 33) == VMCONNECT_VERSION_MALFORMED);
	CHECK(vmconnect_version_check("3.33.1-rc1", 3, 33) == VMCONNECT_VERSION_MALFORMED);
	CHECK(vmconnect_version_check("3.33.9999999999", 3, 33) == VMCONNECT_VERSION_MALFORMED);
}

int main(void)
{
	test_state();
	test_version();

	if (failures != 0)
	{
		fprintf(stderr, "FAILED: %d check(s) failed\n", failures);
		return 1;
	}

	printf("PASS: vmconnect-state and vmconnect-version unit checks\n");
	return 0;
}
