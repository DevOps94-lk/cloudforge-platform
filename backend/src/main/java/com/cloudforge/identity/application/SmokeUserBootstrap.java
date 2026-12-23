package com.cloudforge.identity.application;

import java.util.Set;

import com.cloudforge.identity.domain.EmailAddress;
import com.cloudforge.identity.domain.Role;
import com.cloudforge.identity.domain.User;
import com.cloudforge.identity.repository.UserRepository;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.dao.DataIntegrityViolationException;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.stereotype.Component;

/**
 * Creates the deployment smoke-test user of a new environment: a plain {@link Role#ENGINEER} with no
 * team and no manager, which the deploy pipeline signs in as to check a release. A new environment
 * runs no application until its first release, and that release is only accepted after this sign-in,
 * so the account must exist before anyone could create it by hand.
 *
 * <p>It does nothing unless {@code cloudforge.bootstrap.smoke-user.email} is set, and never changes an
 * existing account (an existing one keeps its password and roles).
 */
@Component
public class SmokeUserBootstrap implements ApplicationRunner {

    private static final Logger log = LoggerFactory.getLogger(SmokeUserBootstrap.class);

    private final BootstrapSmokeUserProperties properties;
    private final UserRepository users;
    private final PasswordPolicy passwordPolicy;
    private final PasswordEncoder passwordEncoder;

    public SmokeUserBootstrap(BootstrapSmokeUserProperties properties, UserRepository users,
            PasswordPolicy passwordPolicy, PasswordEncoder passwordEncoder) {
        this.properties = properties;
        this.users = users;
        this.passwordPolicy = passwordPolicy;
        this.passwordEncoder = passwordEncoder;
    }

    /**
     * @param email    CLOUDFORGE_BOOTSTRAP_SMOKE_USER_EMAIL
     * @param password CLOUDFORGE_BOOTSTRAP_SMOKE_USER_PASSWORD (must satisfy the password policy)
     */
    @ConfigurationProperties("cloudforge.bootstrap.smoke-user")
    public record BootstrapSmokeUserProperties(String email, String password) {

        @Override
        public String toString() {
            return "BootstrapSmokeUserProperties[email=" + email + ", password=<redacted>]";
        }
    }

    /** Not {@code @Transactional}, like {@link AdminBootstrap}: a concurrent duplicate insert is caught. */
    @Override
    public void run(ApplicationArguments args) {
        if (properties.email() == null || properties.email().isBlank()) {
            return;
        }
        String email = EmailAddress.normalize(properties.email());
        if (users.existsByEmail(email)) {
            log.info("Smoke-test user bootstrap skipped: {} already exists and is left unchanged", email);
            return;
        }
        passwordPolicy.validate(properties.password(), email);
        try {
            users.saveAndFlush(new User(email, "Deployment Smoke Test",
                    passwordEncoder.encode(properties.password()), Set.of(Role.ENGINEER)));
            log.info("Smoke-test user created: {}", email);
        } catch (DataIntegrityViolationException e) {
            log.info("Smoke-test user already created by another instance");
        }
    }
}
