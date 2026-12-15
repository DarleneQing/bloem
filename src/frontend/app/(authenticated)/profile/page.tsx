import { Suspense } from "react";
import { getUserProfileServer, isAdminServer } from "@/lib/auth/utils";
import { getProfileSellerStats } from "@/features/profile/queries";
import { ProfilePageLayout } from "@/components/profile/profile-page-layout";
import { ProfileStripeReturn } from "@/components/profile/profile-stripe-return";

export default async function ProfilePage(
  props: {
    searchParams: Promise<{ activate?: string }>;
  }
) {
  const searchParams = await props.searchParams;
  const [resolvedSearchParams, profile, isAdmin, stats] = await Promise.all([
    searchParams,
    getUserProfileServer(),
    isAdminServer(),
    getProfileSellerStats(),
  ]);

  if (!profile) {
    return null;
  }

  return (
    <>
      <Suspense fallback={null}>
        <ProfileStripeReturn />
      </Suspense>
      <ProfilePageLayout
        profile={profile}
        isAdmin={isAdmin}
        stats={stats}
        activateSeller={resolvedSearchParams.activate === "seller"}
      />
    </>
  );
}
