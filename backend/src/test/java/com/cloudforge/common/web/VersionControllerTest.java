package com.cloudforge.common.web;

import static org.assertj.core.api.Assertions.assertThat;

import org.junit.jupiter.api.Test;

class VersionControllerTest {

    @Test
    void reportsTheConfiguredBuildRevision() {
        String sha = "0123456789abcdef0123456789abcdef01234567";

        assertThat(new VersionController(sha).version().revision()).isEqualTo(sha);
    }
}
