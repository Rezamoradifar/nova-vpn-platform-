import { of } from 'rxjs';
import { ZarinpalService } from './zarinpal.service';

function createDeps() {
  const http = { post: jest.fn() };
  const configValues: Record<string, unknown> = {
    ZARINPAL_MERCHANT_ID: 'merchant-123',
    ZARINPAL_CALLBACK_URL: 'https://example.com/wallet/callback',
  };
  const config = {
    getOrThrow: jest.fn((key: string) => {
      const value = configValues[key];
      if (value === undefined) throw new Error(`Missing config ${key}`);
      return value;
    }),
    get: jest.fn((key: string, fallback: unknown) => (key === 'ZARINPAL_SANDBOX' ? true : fallback)),
  };

  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const service = new ZarinpalService(http as any, config as any);
  return { service, http };
}

describe('ZarinpalService', () => {
  describe('requestPayment', () => {
    it('returns the authority and a sandbox StartPay URL on success', async () => {
      const { service, http } = createDeps();
      http.post.mockReturnValue(of({ data: { data: { code: 100, message: 'ok', authority: 'AUTH1' }, errors: [] } }));

      const result = await service.requestPayment(50000, 'test deposit', 'order-1');

      expect(result).toEqual({ authority: 'AUTH1', paymentUrl: 'https://sandbox.zarinpal.com/pg/StartPay/AUTH1' });
      expect(http.post).toHaveBeenCalledWith(
        'https://sandbox.zarinpal.com/pg/v4/payment/request.json',
        expect.objectContaining({ merchant_id: 'merchant-123', amount: 50000 }),
      );
    });

    it('throws when Zarinpal returns a non-100 code', async () => {
      const { service, http } = createDeps();
      http.post.mockReturnValue(of({ data: { data: { code: -9, message: 'bad request', authority: '' }, errors: [] } }));

      await expect(service.requestPayment(50000, 'test', 'order-1')).rejects.toThrow();
    });
  });

  describe('verifyPayment', () => {
    it('reports success for a fresh verification (code 100)', async () => {
      const { service, http } = createDeps();
      http.post.mockReturnValue(of({ data: { data: { code: 100, message: 'ok', ref_id: 12345 }, errors: [] } }));

      const result = await service.verifyPayment(50000, 'AUTH1');

      expect(result).toEqual({ success: true, alreadyVerified: false, refId: '12345', rawCode: 100 });
    });

    it('reports success but flags alreadyVerified for code 101', async () => {
      const { service, http } = createDeps();
      http.post.mockReturnValue(of({ data: { data: { code: 101, message: 'already verified' }, errors: [] } }));

      const result = await service.verifyPayment(50000, 'AUTH1');

      expect(result.success).toBe(true);
      expect(result.alreadyVerified).toBe(true);
    });

    it('reports failure for any other code', async () => {
      const { service, http } = createDeps();
      http.post.mockReturnValue(of({ data: { data: { code: -50, message: 'error' }, errors: [] } }));

      const result = await service.verifyPayment(50000, 'AUTH1');

      expect(result.success).toBe(false);
    });
  });
});
