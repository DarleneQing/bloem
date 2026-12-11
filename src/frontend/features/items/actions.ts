"use server";

import { revalidatePath } from "next/cache";
import { createClient } from "@/lib/supabase/server";
import { isActiveSellerProfile } from "@/lib/auth/utils";
import {
  itemCreationSchema,
  itemUpdateSchema,
  moveToRackSchema,
  privacyToggleSchema,
  addToCartSchema,
  removeFromCartSchema,
} from "@/lib/validations/schemas";
import type { ItemCreationInput, ItemUpdateInput, MoveToRackInput } from "@/lib/validations/schemas";
import { mapReservationRpcError } from "@/lib/cart/map-reservation-error";
import { isGuardRefusal, QR_GUARD_REFUSED_MESSAGE, writeErrorMessage } from "@/lib/supabase/guard-error";

async function assertActiveSellerForSellingPrice(
  supabase: Awaited<ReturnType<typeof createClient>>,
  userId: string,
) {
  const { data: profile } = await supabase
    .from("profiles")
    .select("stripe_payouts_enabled")
    .eq("id", userId)
    .single();

  if (!profile || !isActiveSellerProfile(profile)) {
    return { error: "You must be an active seller to set a selling price" } as const;
  }

  return null;
}

// Upload new item (all authenticated users)
export async function uploadItem(data: ItemCreationInput, imageUrls: string[], thumbnailUrl: string) {
  const parsed = itemCreationSchema.safeParse(data);
  if (!parsed.success) {
    return { error: parsed.error.issues[0].message } as const;
  }
  const validated = parsed.data;
  const supabase = await createClient();

  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) {
    return { error: "Not authenticated" };
  }

  if (validated.sellingPrice != null && validated.sellingPrice > 0) {
    const sellerError = await assertActiveSellerForSellingPrice(supabase, user.id);
    if (sellerError) {
      return sellerError;
    }
  }

  const { data: item, error } = await supabase
    .from("items")
    .insert({
      owner_id: user.id,
      title: validated.title,
      description: validated.description && validated.description.trim() !== "" ? validated.description : null,
      brand_id: validated.brand_id || null,
      category: validated.category,
      subcategory_id: validated.subcategory_id || null,
      size_id: validated.size_id || null,
      condition: validated.condition,
      color_id: validated.color_id || null,
      gender: validated.gender,
      fit: validated.fit || null,
      purchase_price: validated.purchasePrice || null,
      selling_price: validated.sellingPrice || null,
      status: "WARDROBE",
      image_urls: imageUrls,
      thumbnail_url: thumbnailUrl,
    })
    .select()
    .single();

  if (error) {
    return { error: error.message };
  }

  revalidatePath("/wardrobe");
  return { success: true, item };
}

// Update item details (owner only)
export async function updateItem(itemId: string, data: ItemUpdateInput) {
  const parsed = itemUpdateSchema.safeParse(data);
  if (!parsed.success) {
    return { error: parsed.error.issues[0].message } as const;
  }
  const validated = parsed.data;
  const supabase = await createClient();

  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) {
    return { error: "Not authenticated" };
  }

  // Verify ownership
  const { data: existingItem } = await supabase
    .from("items")
    .select("owner_id, status")
    .eq("id", itemId)
    .single();

  if (!existingItem || existingItem.owner_id !== user.id) {
    return { error: "Not authorized" };
  }

  // Cannot update if SOLD
  if (existingItem.status === "SOLD") {
    return { error: "Cannot update items that are sold" };
  }

  if (validated.sellingPrice != null && validated.sellingPrice > 0) {
    const sellerError = await assertActiveSellerForSellingPrice(supabase, user.id);
    if (sellerError) {
      return sellerError;
    }
  }

  const { error } = await supabase
    .from("items")
    .update({
      title: validated.title,
      description: validated.description && validated.description.trim() !== "" ? validated.description : null,
      brand_id: validated.brand_id,
      category: validated.category,
      subcategory_id: validated.subcategory_id,
      size_id: validated.size_id,
      condition: validated.condition,
      color_id: validated.color_id,
      gender: validated.gender,
      fit: validated.fit ?? null,
      purchase_price: validated.purchasePrice !== undefined ? validated.purchasePrice : null,
      selling_price: validated.sellingPrice !== undefined ? validated.sellingPrice : null,
    })
    .eq("id", itemId);

  if (error) {
    return { error: writeErrorMessage(error, "Failed to update item") };
  }

  revalidatePath("/wardrobe");
  revalidatePath(`/wardrobe/${itemId}`);
  return { success: true };
}

// Delete item (owner only, not if LISTED/SOLD)
export async function deleteItem(itemId: string) {
  const supabase = await createClient();

  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) {
    return { error: "Not authenticated" };
  }

  // Verify ownership and check status
  const { data: item } = await supabase
    .from("items")
    .select("owner_id, status, image_urls")
    .eq("id", itemId)
    .single();

  if (!item || item.owner_id !== user.id) {
    return { error: "Not authorized" };
  }

  if (item.status === "SOLD") {
    return { error: "Cannot delete items that are sold" };
  }

  // The database refuses anything but WARDROBE (migration 065).
  if (item.status !== "WARDROBE") {
    return { error: "Take the item off the rack first, then delete it" };
  }

  // Delete the item
  const { error } = await supabase.from("items").delete().eq("id", itemId);

  if (error) {
    return { error: isGuardRefusal(error) ? "Take the item off the rack first, then delete it" : error.message };
  }

  // Note: Image cleanup from storage would be handled separately
  // TODO: Implement image cleanup job

  revalidatePath("/wardrobe");
  return { success: true };
}

// Toggle item privacy (PUBLIC ⟷ PRIVATE)
export async function toggleItemPrivacy(itemId: string) {
  const parsed = privacyToggleSchema.safeParse({ itemId });
  if (!parsed.success) {
    return { error: parsed.error.issues[0].message } as const;
  }
  const validated = parsed.data;
  const supabase = await createClient();

  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) {
    return { error: "Not authenticated" };
  }

  // Get current item status
  const { data: item } = await supabase
    .from("items")
    .select("owner_id, status")
    .eq("id", validated.itemId)
    .single();

  if (!item || item.owner_id !== user.id) {
    return { error: "Not authorized" };
  }

  // Privacy toggle is not applicable - privacy is managed at wardrobe level
  return { error: "Privacy is managed at wardrobe level, not per item" };
}

// Move item to RACK (seller-only)
export async function moveItemToRack(data: MoveToRackInput) {
  const parsed = moveToRackSchema.safeParse(data);
  if (!parsed.success) {
    return { error: parsed.error.issues[0].message } as const;
  }
  const validated = parsed.data;
  const supabase = await createClient();

  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) {
    return { error: "Not authenticated" };
  }

  // Verify user is active seller
  const { data: profile } = await supabase
    .from("profiles")
    .select("stripe_payouts_enabled")
    .eq("id", user.id)
    .single();

  if (!profile || !isActiveSellerProfile(profile)) {
    return { error: "You must be an active seller to prepare items for sale" };
  }

  // Verify ownership and check current status
  const { data: item } = await supabase
    .from("items")
    .select("owner_id, status")
    .eq("id", validated.itemId)
    .single();

  if (!item || item.owner_id !== user.id) {
    return { error: "Not authorized" };
  }

  // Can only move to RACK from WARDROBE status
  if (item.status !== "WARDROBE") {
    return { error: "Can only move wardrobe items to rack" };
  }

  const { error } = await supabase
    .from("items")
    .update({
      status: "RACK",
      selling_price: validated.sellingPrice,
    })
    .eq("id", validated.itemId);

  if (error) {
    return { error: writeErrorMessage(error, "Failed to update item") };
  }

  revalidatePath("/wardrobe");
  revalidatePath(`/wardrobe/${validated.itemId}`);
  return { success: true };
}

// Mark item as sold (owner, RACK items only)
export async function markItemAsSold(itemId: string) {
  const supabase = await createClient();

  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) {
    return { error: "Not authenticated" } as const;
  }

  const { data: item } = await supabase
    .from("items")
    .select("owner_id, status")
    .eq("id", itemId)
    .single();

  if (!item || item.owner_id !== user.id) {
    return { error: "Not authorized" } as const;
  }

  if (item.status !== "RACK") {
    return { error: "Only items ready for sale can be marked as sold" } as const;
  }

  const soldAt = new Date().toISOString();

  // .select() so a 0-row match (item left RACK between the read and the write)
  // is detectable — Supabase reports no error when an update matches nothing.
  const { data: soldRows, error: itemError } = await supabase
    .from("items")
    .update({
      status: "SOLD",
      sold_at: soldAt,
      updated_at: soldAt,
    })
    .eq("id", itemId)
    .eq("status", "RACK")
    .select("id");

  if (itemError) {
    return { error: writeErrorMessage(itemError, "Failed to mark item as sold") } as const;
  }

  if (!soldRows?.length) {
    return {
      error: "This item is no longer ready for sale — refresh the page and try again",
    } as const;
  }

  // The item is SOLD from here on, so bust the caches before reporting anything
  // — the QR error path below must not leave it rendering as still available.
  revalidatePath("/wardrobe");
  revalidatePath(`/wardrobe/${itemId}`);

  // RACK items are not required to carry a tag (moveItemToRack never links one,
  // and removeFromRack treats the linked code as optional), so read it first —
  // same as removeFromRack. Without this, a 0-row update could not be told apart
  // from "there was never a tag", and every untagged item would report failure.
  const { data: linkedQrCode } = await supabase
    .from("qr_codes")
    .select("id")
    .eq("item_id", itemId)
    .eq("status", "LINKED")
    .maybeSingle();

  if (linkedQrCode) {
    const { data: qrRows, error: qrError } = await supabase
      .from("qr_codes")
      .update({
        status: "SOLD",
        updated_at: soldAt,
      })
      .eq("id", linkedQrCode.id)
      .eq("status", "LINKED")
      .select("id");

    // The item is SOLD but a tag we know exists still reads LINKED. Surfacing
    // beats a silent mismatch that would let the QR keep scanning as available.
    if (qrError || !qrRows?.length) {
      console.error("QR code sold-status update failed:", qrError ?? "0 rows matched");
      return {
        error:
          `Item marked as sold, but its QR tag could not be updated. ${isGuardRefusal(qrError) ? QR_GUARD_REFUSED_MESSAGE : "Refresh, and contact support if the tag still scans as available."}`,
      } as const;
    }
  }

  return { success: true } as const;
}

// Unlink item from QR code and remove from RACK
export async function removeFromRack(itemId: string) {
  const supabase = await createClient();

  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) {
    return { error: "Not authenticated" };
  }

  // Verify ownership and check current status
  const { data: item } = await supabase
    .from("items")
    .select("owner_id, status")
    .eq("id", itemId)
    .single();

  if (!item || item.owner_id !== user.id) {
    return { error: "Not authorized" };
  }

  if (item.status !== "RACK") {
    return { error: "Item is not in rack" };
  }

  // Find the QR code linked to this item
  const { data: linkedQRCode } = await supabase
    .from("qr_codes")
    .select("id, code, status")
    .eq("item_id", itemId)
    .eq("status", "LINKED")
    .maybeSingle();

  // Unlink QR code if it exists
  if (linkedQRCode) {
    const { error: unlinkError } = await supabase
      .from("qr_codes")
      .update({
        status: "UNUSED",
        item_id: null,
        linked_at: null,
        updated_at: new Date().toISOString(),
      })
      .eq("id", linkedQRCode.id);

    if (unlinkError) {
      return { error: `Failed to unlink QR code: ${writeErrorMessage(unlinkError, "unknown error", QR_GUARD_REFUSED_MESSAGE)}` };
    }
  }

  // Update item: change status from RACK to WARDROBE
  const { error } = await supabase
    .from("items")
    .update({
      status: "WARDROBE",
      market_id: null,
      listed_at: null,
      updated_at: new Date().toISOString(),
    })
    .eq("id", itemId);

  if (error) {
    return { error: writeErrorMessage(error, "Failed to update item") };
  }

  revalidatePath("/wardrobe");
  revalidatePath(`/wardrobe/${itemId}`);
  return { success: true };
}

// ============================================================================
// CART MANAGEMENT ACTIONS
// ============================================================================

/**
 * Add item to cart
 * Creates cart if needed, reserves item for 15 minutes
 */
export async function addToCart(itemId: string) {
  try {
    const validated = addToCartSchema.parse({ itemId });
    const supabase = await createClient();

    const {
      data: { user },
    } = await supabase.auth.getUser();

    if (!user) {
      return { error: "Not authenticated" };
    }

    const { data, error } = await supabase
      .rpc("rpc_reserve_cart_item", { p_item_id: validated.itemId })
      .single<{
        cart_item_id: string;
        cart_id: string;
        item_id: string;
        expires_at: string;
      }>();

    if (error) {
      console.error("Reservation RPC error:", error);
      return { error: mapReservationRpcError(error) };
    }

    if (!data) {
      return { error: "Failed to reserve item" };
    }

    const cartItem = {
      id: data.cart_item_id,
      cart_id: data.cart_id,
      item_id: data.item_id,
      expires_at: data.expires_at,
    };

    revalidatePath(`/items/${validated.itemId}`);

    const { data: qrRow } = await supabase
      .from("qr_codes")
      .select("code")
      .eq("item_id", validated.itemId)
      .eq("status", "LINKED")
      .maybeSingle();

    if (qrRow?.code) {
      revalidatePath(`/qr/${qrRow.code}`);
    }

    return {
      success: true,
      cartItem,
      expiresAt: data.expires_at,
      message: "Item added to cart",
    };
  } catch (error) {
    console.error("Add to cart error:", error);
    if (error instanceof Error) {
      return { error: error.message };
    }
    return { error: "Failed to add item to cart" };
  }
}

/**
 * Remove item from cart
 * Automatically returns item to RACK status via database trigger
 */
export async function removeFromCart(cartItemId: string) {
  try {
    const validated = removeFromCartSchema.parse({ cartItemId });
    const supabase = await createClient();

    const {
      data: { user },
    } = await supabase.auth.getUser();

    if (!user) {
      return { error: "Not authenticated" };
    }

    // Verify cart_item belongs to user's cart
    const { data: cartItem, error: fetchError } = await supabase
      .from("cart_items")
      .select("id, item_id, cart_id, carts!inner(user_id)")
      .eq("id", validated.cartItemId)
      .single();

    if (fetchError || !cartItem) {
      return { error: "Cart item not found" };
    }

    const cart = cartItem.carts as unknown as { user_id: string };
    if (cart.user_id !== user.id) {
      return { error: "Not authorized to remove this item" };
    }

    // Delete cart_item (trigger will return item to RACK)
    const { error: deleteError } = await supabase
      .from("cart_items")
      .delete()
      .eq("id", validated.cartItemId);

    if (deleteError) {
      console.error("Cart item deletion error:", deleteError);
      return { error: "Failed to remove item from cart" };
    }

    revalidatePath(`/items/${cartItem.item_id}`);
    revalidatePath("/scan");

    return {
      success: true,
      message: "Item removed from cart",
    };
  } catch (error) {
    console.error("Remove from cart error:", error);
    if (error instanceof Error) {
      return { error: error.message };
    }
    return { error: "Failed to remove item from cart" };
  }
}

// Reservation extension lives at POST /api/carts/items/[id]/extend, which is
// what components/cart/checkout-view.tsx calls. The server action that used to
// duplicate it here had no call sites and has been removed.

// Expired-cart cleanup lives in the DB: cleanup_expired_cart_items() runs every
// 5 minutes via pg_cron (migration 027). The unauthenticated server action that
// used to duplicate it here had no call sites and has been removed.

