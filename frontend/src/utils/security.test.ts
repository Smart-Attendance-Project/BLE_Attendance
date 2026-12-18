import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  extractErrorMessage,
  isValidPassword,
  normalizeAuthUser,
  sanitizeDownloadFilename,
} from "./security.ts";

describe("Frontend security helpers", () => {
  it("normalizes teacher and admin users and rejects unexpected roles", () => {
    assert.deepEqual(
      normalizeAuthUser({
        id: "u1",
        full_name: "Prof. Shah",
        role: "teacher",
        is_super_admin: false,
      }),
      { id: "u1", full_name: "Prof. Shah", role: "teacher", is_super_admin: false },
    );

    assert.equal(
      normalizeAuthUser({
        id: "u2",
        full_name: "Student Escalation",
        role: "student",
        is_super_admin: true,
      }),
      null,
    );
    assert.equal(normalizeAuthUser({ id: "", full_name: "X", role: "admin" }), null);
    assert.equal(normalizeAuthUser(null), null);
  });

  it("extracts string and FastAPI array error details safely without crashing", () => {
    assert.equal(
      extractErrorMessage({ response: { data: { detail: "Forbidden" } } }),
      "Forbidden",
    );
    assert.equal(
      extractErrorMessage({
        response: {
          data: {
            detail: [
              { loc: ["body", "password"], msg: "String should have at least 6 characters" },
            ],
          },
        },
      }),
      "String should have at least 6 characters",
    );
    assert.equal(
      extractErrorMessage({ response: { data: { detail: { nested: 123 } } } }, "Fallback"),
      "Fallback",
    );
  });

  it("enforces password length bounds and sanitizes export filenames", () => {
    assert.equal(isValidPassword("12345"), false);
    assert.equal(isValidPassword("ValidPass1!"), true);
    assert.equal(isValidPassword("x".repeat(129)), false);
    assert.equal(
      sanitizeDownloadFilename("../evil\r\nname.xlsx"),
      ".._evil__name.xlsx",
    );
  });
});
