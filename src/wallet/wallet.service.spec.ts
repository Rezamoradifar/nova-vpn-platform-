import { NotFoundException } from '@nestjs/common';
import { WalletService } from './wallet.service';

function createDeps() {
  const prisma = {
    wallet: {
      findUnique: jest.fn(),
      create: jest.fn(),
      update: jest.fn(),
    },
    transaction: {
      findUnique: jest.fn(),
      create: jest.fn(),
      update: jest.fn(),
    },
    $transaction: jest.fn(async (ops: unknown[]) => Promise.all(ops)),
  };

  const zarinpal = {
    requestPayment: jest.fn(),
    verifyPayment: jest.fn(),
  };

  const lock = {
    withLock: jest.fn(async (_key: string, _ttl: number, fn: () => Promise<unknown>) => fn()),
  };

  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const service = new WalletService(prisma as any, zarinpal as any, lock as any);
  return { service, prisma, zarinpal, lock };
}

describe('WalletService', () => {
  describe('getOrCreateWallet', () => {
    it('returns the existing wallet if one exists', async () => {
      const { service, prisma } = createDeps();
      const wallet = { id: 'w1', userId: 'u1', balanceToman: 1000 };
      prisma.wallet.findUnique.mockResolvedValue(wallet);

      await expect(service.getOrCreateWallet('u1')).resolves.toEqual(wallet);
      expect(prisma.wallet.create).not.toHaveBeenCalled();
    });

    it('creates a new wallet if none exists', async () => {
      const { service, prisma } = createDeps();
      prisma.wallet.findUnique.mockResolvedValue(null);
      const created = { id: 'w2', userId: 'u2', balanceToman: 0 };
      prisma.wallet.create.mockResolvedValue(created);

      await expect(service.getOrCreateWallet('u2')).resolves.toEqual(created);
    });
  });

  describe('createDepositRequest', () => {
    it('creates a pending transaction, requests payment, and stores the authority', async () => {
      const { service, prisma, zarinpal } = createDeps();
      prisma.wallet.findUnique.mockResolvedValue({ id: 'w1', userId: 'u1', balanceToman: 0 });
      prisma.transaction.create.mockResolvedValue({ id: 't1', walletId: 'w1', amountToman: 50000, status: 'PENDING' });
      zarinpal.requestPayment.mockResolvedValue({ authority: 'AUTH123', paymentUrl: 'https://sandbox.zarinpal.com/pg/StartPay/AUTH123' });
      prisma.transaction.update.mockResolvedValue({ id: 't1', authority: 'AUTH123' });

      const result = await service.createDepositRequest('u1', 50000);

      expect(zarinpal.requestPayment).toHaveBeenCalledWith(50000, expect.any(String), 't1');
      expect(prisma.transaction.update).toHaveBeenCalledWith({ where: { id: 't1' }, data: { authority: 'AUTH123' } });
      expect(result.paymentUrl).toBe('https://sandbox.zarinpal.com/pg/StartPay/AUTH123');
    });
  });

  describe('handleCallback', () => {
    it('throws NotFoundException for an unknown authority', async () => {
      const { service, prisma } = createDeps();
      prisma.transaction.findUnique.mockResolvedValue(null);

      await expect(service.handleCallback('missing', 'OK')).rejects.toBeInstanceOf(NotFoundException);
    });

    it('short-circuits without re-verifying if the transaction is already completed', async () => {
      const { service, prisma, zarinpal } = createDeps();
      prisma.transaction.findUnique.mockResolvedValue({ id: 't1', status: 'COMPLETED', amountToman: 50000 });

      const result = await service.handleCallback('AUTH1', 'OK');

      expect(result).toEqual({ success: true, amountToman: 50000 });
      expect(zarinpal.verifyPayment).not.toHaveBeenCalled();
    });

    it('marks the transaction failed when Zarinpal reports a non-OK status', async () => {
      const { service, prisma } = createDeps();
      prisma.transaction.findUnique.mockResolvedValue({ id: 't1', status: 'PENDING', amountToman: 50000 });
      prisma.transaction.update.mockResolvedValue({});

      const result = await service.handleCallback('AUTH1', 'NOK');

      expect(result).toEqual({ success: false });
      expect(prisma.transaction.update).toHaveBeenCalledWith({ where: { id: 't1' }, data: { status: 'FAILED' } });
    });

    it('verifies and credits the wallet exactly once on a successful payment', async () => {
      const { service, prisma, zarinpal } = createDeps();
      const pendingTx = { id: 't1', walletId: 'w1', authority: 'AUTH1', status: 'PENDING', amountToman: 50000 };
      prisma.transaction.findUnique.mockResolvedValue(pendingTx);
      zarinpal.verifyPayment.mockResolvedValue({ success: true, alreadyVerified: false, refId: 'REF1' });
      prisma.transaction.update.mockResolvedValue({});
      prisma.wallet.update.mockResolvedValue({});

      const result = await service.handleCallback('AUTH1', 'OK');

      expect(result).toEqual({ success: true, amountToman: 50000 });
      expect(zarinpal.verifyPayment).toHaveBeenCalledWith(50000, 'AUTH1');
      expect(prisma.$transaction).toHaveBeenCalledTimes(1);
      expect(prisma.wallet.update).toHaveBeenCalledWith({
        where: { id: 'w1' },
        data: { balanceToman: { increment: 50000 } },
      });
    });

    it('does not credit the wallet twice for the same authority (idempotent verify)', async () => {
      const { service, prisma, zarinpal } = createDeps();
      const pendingTx = { id: 't1', walletId: 'w1', authority: 'AUTH1', status: 'PENDING', amountToman: 50000 };
      const completedTx = { ...pendingTx, status: 'COMPLETED' };
      prisma.transaction.findUnique
        .mockResolvedValueOnce(pendingTx) // handleCallback outer check, 1st call
        .mockResolvedValueOnce(pendingTx) // verifyAndCredit fetch, 1st call
        .mockResolvedValueOnce(completedTx); // handleCallback outer check, 2nd call short-circuits here
      zarinpal.verifyPayment.mockResolvedValue({ success: true, alreadyVerified: false, refId: 'REF1' });
      prisma.transaction.update.mockResolvedValue({});
      prisma.wallet.update.mockResolvedValue({});

      await service.handleCallback('AUTH1', 'OK');
      await service.handleCallback('AUTH1', 'OK');

      expect(zarinpal.verifyPayment).toHaveBeenCalledTimes(1);
      expect(prisma.wallet.update).toHaveBeenCalledTimes(1);
    });

    it('does not verify when a concurrent request already holds the lock', async () => {
      const { service, prisma, zarinpal, lock } = createDeps();
      const pendingTx = { id: 't1', walletId: 'w1', authority: 'AUTH1', status: 'PENDING', amountToman: 50000 };
      prisma.transaction.findUnique.mockResolvedValue(pendingTx);
      lock.withLock.mockResolvedValue(null); // simulate a concurrent in-flight verification

      const result = await service.handleCallback('AUTH1', 'OK');

      expect(zarinpal.verifyPayment).not.toHaveBeenCalled();
      expect(result.success).toBe(false);
    });
  });
});
