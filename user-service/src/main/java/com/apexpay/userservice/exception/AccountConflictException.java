package com.apexpay.userservice.exception;

/** Thrown when a Keycloak account cannot be linked to an existing ApexPay user. */
public class AccountConflictException extends RuntimeException {
    public AccountConflictException(String message) {
        super(message);
    }
}
