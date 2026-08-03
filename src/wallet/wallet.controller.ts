import { Controller, Get, Param, Query, Res, UseGuards } from '@nestjs/common';
import { ApiBearerAuth, ApiTags } from '@nestjs/swagger';
import type { Response } from 'express';
import { JwtAuthGuard } from '../auth/jwt-auth.guard';
import { WalletService } from './wallet.service';

@ApiTags('wallet')
@Controller('wallet')
export class WalletController {
  constructor(private readonly walletService: WalletService) {}

  /**
   * Zarinpal redirects the user's browser here after payment. Must stay
   * unauthenticated — Zarinpal calls it directly, not through our bot/API.
   */
  @Get('callback')
  async callback(@Query('Authority') authority: string, @Query('Status') status: string, @Res() res: Response): Promise<void> {
    const result = await this.walletService.handleCallback(authority, status);
    const html = result.success
      ? `<h1>Payment successful</h1><p>${result.amountToman} Toman was added to your wallet. You can return to Telegram now.</p>`
      : '<h1>Payment failed or cancelled</h1><p>No amount was charged. Return to Telegram and try again.</p>';
    res.status(200).send(html);
  }

  @Get('admin/:userId')
  @UseGuards(JwtAuthGuard)
  @ApiBearerAuth()
  async adminLookup(@Param('userId') userId: string) {
    const [balanceToman, transactions] = await Promise.all([
      this.walletService.getBalance(userId),
      this.walletService.listTransactions(userId),
    ]);
    return { userId, balanceToman, transactions };
  }
}
