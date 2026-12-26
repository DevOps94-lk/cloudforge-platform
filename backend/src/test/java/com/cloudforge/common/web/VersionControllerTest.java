package com.cloudforge.common.web;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Clock;
import java.time.Instant;
import java.time.ZoneOffset;

import org.junit.jupiter.api.Test;

class VersionControllerTest {

    private static final Instant START = Instant.parse("2026-12-26T09:30:00Z");

    @Test
    void reportsTheConfiguredBuildRevision() {
        String sha = "0123456789abcdef0123456789abcdef01234567";

        assertThat(new VersionController(sha, Clock.fixed(START, ZoneOffset.UTC)).version().revision()).isEqualTo(sha);
    }

    @Test
    void reportsWhenThisInstanceStartedAndKeepsIt() {
        Clock clock = Clock.fixed(START, ZoneOffset.UTC);
        VersionController controller = new VersionController("abc", clock);

        assertThat(controller.version().startedAt()).isEqualTo(START);
        assertThat(controller.version().startedAt()).isEqualTo(controller.version().startedAt());
    }
}
