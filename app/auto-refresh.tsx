"use client";
import { useEffect } from "react";
import { useRouter } from "next/navigation";

// Fetches fresh numbers for the wall every few seconds, only while the wall is open.
// (Replaces <meta http-equiv="refresh">, whose timer kept running after moving to
// History or Settings and sent the browser back to the wall.)
export function AutoRefresh({ seconds = 30 }: { seconds?: number }) {
  const router = useRouter();
  useEffect(() => {
    const t = setInterval(() => router.refresh(), seconds * 1000);
    return () => clearInterval(t);
  }, [router, seconds]);
  return null;
}
