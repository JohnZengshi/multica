import { describe, expect, it } from "vitest";
import { ApiError } from "../api/client";
import { isExpectedCookieAuthInitFailure } from "./auth-initializer";

describe("isExpectedCookieAuthInitFailure", () => {
  it("treats 401 ApiError as an expected anonymous cookie-auth probe", () => {
    expect(
      isExpectedCookieAuthInitFailure(
        new ApiError("missing authorization", 401, "Unauthorized"),
      ),
    ).toBe(true);
  });

  it("keeps non-401 failures on the error path", () => {
    expect(
      isExpectedCookieAuthInitFailure(
        new ApiError("internal server error", 500, "Internal Server Error"),
      ),
    ).toBe(false);
  });

  it("keeps non-ApiError values on the error path", () => {
    expect(isExpectedCookieAuthInitFailure(new Error("boom"))).toBe(false);
  });
});
