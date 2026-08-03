import { HttpModule } from '@nestjs/axios';
import { Module } from '@nestjs/common';
import { ZarinpalService } from './zarinpal.service';

@Module({
  imports: [HttpModule],
  providers: [ZarinpalService],
  exports: [ZarinpalService],
})
export class ZarinpalModule {}
