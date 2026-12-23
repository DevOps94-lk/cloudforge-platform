package com.cloudforge.identity.application;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.verifyNoInteractions;
import static org.mockito.Mockito.when;

import com.cloudforge.common.error.BusinessRuleViolationException;
import com.cloudforge.identity.application.SmokeUserBootstrap.BootstrapSmokeUserProperties;
import com.cloudforge.identity.domain.Role;
import com.cloudforge.identity.domain.User;
import com.cloudforge.identity.repository.UserRepository;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.ArgumentCaptor;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;
import org.springframework.security.crypto.password.NoOpPasswordEncoder;

@ExtendWith(MockitoExtension.class)
class SmokeUserBootstrapTest {

    @Mock
    UserRepository users;

    final PasswordPolicy policy = new PasswordPolicy();

    @SuppressWarnings("deprecation") // the hash itself does not matter here
    SmokeUserBootstrap bootstrap(String email, String password) {
        return new SmokeUserBootstrap(new BootstrapSmokeUserProperties(email, password), users, policy,
                NoOpPasswordEncoder.getInstance());
    }

    @Test
    void doesNothingWithoutAnEmail() {
        bootstrap(" ", "irrelevant").run(null);
        verifyNoInteractions(users);
    }

    @Test
    void createsAPlainEngineer() {
        when(users.existsByEmail("smoke@example.com")).thenReturn(false);

        bootstrap("Smoke@Example.com", "Tq7vLm2xRw9sKp4n").run(null);

        ArgumentCaptor<User> saved = ArgumentCaptor.forClass(User.class);
        verify(users).saveAndFlush(saved.capture());
        assertThat(saved.getValue().getEmail()).isEqualTo("smoke@example.com");
        assertThat(saved.getValue().getRoles()).containsExactly(Role.ENGINEER);
        assertThat(saved.getValue().getManagerId()).isNull();
    }

    @Test
    void neverChangesAnExistingAccount() {
        when(users.existsByEmail("smoke@example.com")).thenReturn(true);

        bootstrap("smoke@example.com", "Tq7vLm2xRw9sKp4n").run(null);

        verify(users, never()).saveAndFlush(any());
    }

    @Test
    void refusesAWeakPassword() {
        when(users.existsByEmail("smoke@example.com")).thenReturn(false);

        assertThatThrownBy(() -> bootstrap("smoke@example.com", "short").run(null))
                .isInstanceOf(BusinessRuleViolationException.class);
        verify(users, never()).saveAndFlush(any());
    }
}
