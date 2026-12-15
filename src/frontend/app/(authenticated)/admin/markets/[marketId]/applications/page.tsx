import { requireAdminServer } from "@/lib/auth/utils";
import { AdminMarketApplications } from "@/components/admin/AdminMarketApplications";

interface AdminMarketApplicationsPageProps {
  params: Promise<{ marketId: string }>;
}

export default async function AdminMarketApplicationsPage(props: AdminMarketApplicationsPageProps) {
  const params = await props.params;
  await requireAdminServer();

  return (
    <div className="mx-auto w-full max-w-lg px-4 py-4 md:max-w-4xl md:py-6 lg:max-w-5xl">
      <AdminMarketApplications marketId={params.marketId} />
    </div>
  );
}
