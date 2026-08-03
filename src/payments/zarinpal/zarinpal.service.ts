import { HttpService } from '@nestjs/axios';
import { Injectable, Logger } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { firstValueFrom } from 'rxjs';
import { ZarinpalRequestResponse, ZarinpalRequestResult, ZarinpalVerifyResponse, ZarinpalVerifyResult } from './zarinpal.types';

/**
 * Thin client for Zarinpal's v4 payment REST API. Amounts are always in
 * Toman (not Rial) to match what the v4 `amount` field expects.
 *
 * Docs: https://docs.zarinpal.com/paymentGateway/
 */
@Injectable()
export class ZarinpalService {
  private readonly logger = new Logger(ZarinpalService.name);
  private readonly merchantId: string;
  private readonly sandbox: boolean;
  private readonly callbackUrl: string;

  constructor(
    private readonly http: HttpService,
    private readonly config: ConfigService,
  ) {
    this.merchantId = this.config.getOrThrow<string>('ZARINPAL_MERCHANT_ID');
    this.sandbox = this.config.get<boolean>('ZARINPAL_SANDBOX', true);
    this.callbackUrl = this.config.getOrThrow<string>('ZARINPAL_CALLBACK_URL');
  }

  private get apiBase(): string {
    return this.sandbox ? 'https://sandbox.zarinpal.com/pg/v4/payment' : 'https://payment.zarinpal.com/pg/v4/payment';
  }

  private get startPayBase(): string {
    return this.sandbox ? 'https://sandbox.zarinpal.com/pg/StartPay' : 'https://payment.zarinpal.com/pg/StartPay';
  }

  async requestPayment(amountToman: number, description: string, orderId: string): Promise<ZarinpalRequestResult> {
    const { data } = await firstValueFrom(
      this.http.post<ZarinpalRequestResponse>(`${this.apiBase}/request.json`, {
        merchant_id: this.merchantId,
        amount: amountToman,
        description,
        callback_url: this.callbackUrl,
        metadata: { order_id: orderId },
      }),
    );

    if (data.data?.code !== 100) {
      this.logger.error(`Zarinpal payment request failed: ${JSON.stringify(data)}`);
      throw new Error(`Zarinpal payment request failed with code ${data.data?.code}`);
    }

    return {
      authority: data.data.authority,
      paymentUrl: `${this.startPayBase}/${data.data.authority}`,
    };
  }

  async verifyPayment(amountToman: number, authority: string): Promise<ZarinpalVerifyResult> {
    const { data } = await firstValueFrom(
      this.http.post<ZarinpalVerifyResponse>(`${this.apiBase}/verify.json`, {
        merchant_id: this.merchantId,
        amount: amountToman,
        authority,
      }),
    );

    const code = data.data?.code;
    // 100 = verified for the first time, 101 = already verified previously.
    // Both mean "this payment is genuine" — callers must still only credit
    // a wallet once, since 101 signals a duplicate verify attempt.
    if (code === 100 || code === 101) {
      return {
        success: true,
        alreadyVerified: code === 101,
        refId: data.data.ref_id !== undefined ? String(data.data.ref_id) : undefined,
        rawCode: code,
      };
    }

    this.logger.warn(`Zarinpal verify failed: ${JSON.stringify(data)}`);
    return { success: false, alreadyVerified: false, rawCode: code };
  }
}
