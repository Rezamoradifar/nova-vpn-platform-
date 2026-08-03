export interface ZarinpalRequestResult {
  authority: string;
  paymentUrl: string;
}

export interface ZarinpalVerifyResult {
  success: boolean;
  alreadyVerified: boolean;
  refId?: string;
  rawCode?: number;
}

export interface ZarinpalRequestResponse {
  data: { code: number; message: string; authority: string };
  errors: unknown[];
}

export interface ZarinpalVerifyResponse {
  data: { code: number; message: string; ref_id?: number; card_pan?: string };
  errors: unknown[];
}
