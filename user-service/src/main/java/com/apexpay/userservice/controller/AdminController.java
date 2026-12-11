package com.apexpay.userservice.controller;

import com.apexpay.userservice.dto.AdminUserResponse;
import com.apexpay.userservice.dto.PageResponse;
import com.apexpay.userservice.dto.UserSummaryResponse;
import com.apexpay.userservice.service.AdminService;
import lombok.RequiredArgsConstructor;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

/**
 * Admin portal APIs. Every path under /api/admin requires the ADMIN role
 * (see SecurityConfig); customers get 403.
 */
@RestController
@RequestMapping("/api/admin")
@RequiredArgsConstructor
public class AdminController {

    private final AdminService adminService;

    @GetMapping("/users")
    public PageResponse<AdminUserResponse> users(@RequestParam(required = false) String search,
                                                 @RequestParam(defaultValue = "0") int page,
                                                 @RequestParam(defaultValue = "20") int size) {
        return adminService.listUsers(search, page, size);
    }

    @GetMapping("/users/summary")
    public UserSummaryResponse summary() {
        return adminService.summary();
    }
}
