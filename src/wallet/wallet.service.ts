import { Injectable, Logger, NotFoundException } from '@nestjs/common';
import type { Transaction, Wallet } from '@prisma/client';
import { ZarinpalService } from '../payments/zarinpal/zarinpal.service';
import { PrismaService } from '../prisma/prisma.service';
import { RedisLockService } from '../redis/redis-lock.service';

export interface CallbackResult {
  success: boolean;
  amountToman?: number;
}

@Injectable()
export class WalletService {
  private readonly logger = new Logger(WalletService.name);

  constructor(
    private readonly prisma: PrismaService,
    private readonly zarinpal: ZarinpalService,
    private readonly lock: RedisLockService,
  ) {}

  async getOrCreateWallet(userId: string): Promise<Wallet> {
    const existing = await this.prisma.wallet.findUnique({ where: { userId } });
    if (existing) {
      return existing;
    }
    return this.prisma.wallet.create({ data: { userId } });
  }

  async createDepositRequest(userId: string, amountToman: number): Promise<{ paymentUrl: string; transaction: Transaction }> {
    const wallet = await this.getOrCreateWallet(userId);

    const transaction = await this.prisma.transaction.create({
      data: {
        walletId: wallet.id,
        type: 'DEPOSIT',
        status: 'PENDING',
        gateway: 'ZARINPAL',
        amountToman,
      },
    });

    const { authority, paymentUrl } = await this.zarinpal.requestPayment(
      amountToman,
      `Wallet deposit for user ${userId}`,
      transaction.id,
    );

    const updated = await this.prisma.transaction.update({ where: { id: transaction.id }, data: { authority } });

    return { paymentUrl, transaction: updated };
  }

  /**
   * Handles the browser redirect Zarinpal sends the user back to after
   * payment. Verifies the payment with Zarinpal and credits the wallet
   * exactly once, even if this is called more than once for the same
   * authority (page refresh, duplicate redirect, etc.) — guarded by a DB
   * status check plus a Redis lock around the verify-and-credit section.
   */
  async handleCallback(authority: string, status: string): Promise<CallbackResult> {
    const transaction = await this.prisma.transaction.findUnique({ where: { authority } });
    if (!transaction) {
      throw new NotFoundException(`No transaction found for authority ${authority}`);
    }

    if (transaction.status === 'COMPLETED') {
      return { success: true, amountToman: transaction.amountToman };
    }

    if (status !== 'OK') {
      await this.prisma.transaction.update({ where: { id: transaction.id }, data: { status: 'FAILED' } });
      return { success: false };
    }

    const result = await this.lock.withLock(`zarinpal:verify:${authority}`, 15_000, () => this.verifyAndCredit(authority));

    if (result !== null) {
      return result;
    }

    // Lock not acquired — another request is already verifying this exact
    // authority concurrently. Report whatever the DB says once it settles.
    const settled = await this.prisma.transaction.findUnique({ where: { authority } });
    return { success: settled?.status === 'COMPLETED', amountToman: settled?.amountToman };
  }

  private async verifyAndCredit(authority: string): Promise<CallbackResult> {
    const fresh = await this.prisma.transaction.findUnique({ where: { authority } });
    if (!fresh) {
      throw new NotFoundException(`No transaction found for authority ${authority}`);
    }
    if (fresh.status === 'COMPLETED') {
      return { success: true, amountToman: fresh.amountToman };
    }

    const verification = await this.zarinpal.verifyPayment(fresh.amountToman, authority);
    if (!verification.success) {
      await this.prisma.transaction.update({ where: { id: fresh.id }, data: { status: 'FAILED' } });
      return { success: false };
    }

    await this.prisma.$transaction([
      this.prisma.transaction.update({
        where: { id: fresh.id },
        data: { status: 'COMPLETED', refId: verification.refId },
      }),
      this.prisma.wallet.update({
        where: { id: fresh.walletId },
        data: { balanceToman: { increment: fresh.amountToman } },
      }),
    ]);

    this.logger.log(`Wallet ${fresh.walletId} credited ${fresh.amountToman} Toman (authority ${authority})`);
    return { success: true, amountToman: fresh.amountToman };
  }

  async getBalance(userId: string): Promise<number> {
    const wallet = await this.getOrCreateWallet(userId);
    return wallet.balanceToman;
  }

  async listTransactions(userId: string): Promise<Transaction[]> {
    const wallet = await this.getOrCreateWallet(userId);
    return this.prisma.transaction.findMany({ where: { walletId: wallet.id }, orderBy: { createdAt: 'desc' } });
  }
}
